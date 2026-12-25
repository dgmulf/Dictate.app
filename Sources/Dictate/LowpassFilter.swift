import CoreAudio
import AudioToolbox
import Foundation

// Two cascaded one-pole filters per channel. No buffering or work between callbacks.
struct BassFilter {
    private let alpha: Float
    private var first: Float = 0
    private var second: Float = 0

    init(rate: Double) {
        alpha = Float(1 - exp(-2 * Double.pi * 280 / rate))
    }

    mutating func process(_ sample: Float) -> Float {
        first += alpha * (sample - first)
        second += alpha * (first - second)
        return second * 0.55
    }
}

final class LowpassFilter {
    // Only this queue owns the graph. A prepared graph has no running IO.
    private let queue = DispatchQueue(label: "Dictate.LowpassFilter", qos: .userInitiated)
    private var graph: PlaybackGraph?
    private var restore: (() -> Void)?

    @available(macOS 14.2, *)
    func prepare() {
        queue.async { [self] in
            guard restore == nil, let route = OutputRoute.current() else { return }
            prepare(route)
        }
    }

    @available(macOS 14.2, *)
    private func prepare(_ route: OutputRoute) {
        if graph?.route != route {
            graph = nil
            graph = install(on: route)
        }
    }

    @available(macOS 14.2, *)
    func start(warning: @escaping @MainActor (String) -> Void) {
        queue.async { [self] in
            guard restore == nil, let route = OutputRoute.current() else { return }
            let reused = graph?.route == route
            captureLog.notice("Lowpass filter starting")
            defer { captureLog.notice("Lowpass filter start returned") }
            prepare(route)
            if activate() { return }
            // A stopped aggregate can become invalid after sleep or a device reset.
            if reused {
                prepare(route)
                if activate() { return }
            }
            restore = lower(route.device)
            let status = restore == nil ? "Playback unchanged." : "Volume lowered."
            DispatchQueue.main.async {
                warning("Lowpass filter unavailable. \(status) Check System Audio Recording permission.")
            }
        }
    }

    private func activate() -> Bool {
        guard let graph, graph.start() else {
            self.graph = nil
            return false
        }
        restore = { [weak self] in
            if !graph.stop() { self?.graph = nil }
        }
        return true
    }

    func stop() {
        queue.async { [self] in
            guard let restore = self.restore else { return }
            captureLog.notice("Lowpass filter stopping")
            restore()
            captureLog.notice("Lowpass filter stop returned")
            self.restore = nil
        }
    }

    func discard() {
        stop()
        queue.async { [self] in graph = nil }
    }

    func shutdown() {
        discard()
        queue.sync {}
    }
}

private struct OutputRoute: Equatable {
    let device: AudioDeviceID
    let rate: Double

    static func current() -> Self? {
        var output: AudioDeviceID = 0
        var rate = 0.0
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &output),
              output != 0 else { return nil }
        _ = read(output, kAudioDevicePropertyNominalSampleRate, &rate)
        return Self(device: output, rate: rate)
    }
}

private final class PlaybackGraph {
    let route: OutputRoute
    let start: () -> Bool
    let stop: () -> Bool
    private let destroy: () -> Void

    init(route: OutputRoute, start: @escaping () -> Bool, stop: @escaping () -> Bool,
         destroy: @escaping () -> Void) {
        self.route = route
        self.start = start
        self.stop = stop
        self.destroy = destroy
    }

    deinit { destroy() }
}

private func read<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                     _ value: inout T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
    var size = UInt32(MemoryLayout<T>.size)
    return withUnsafeMutableBytes(of: &value) {
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!) == noErr
    }
}

private func lower(_ device: AudioDeviceID) -> (() -> Void)? {
    let selector = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
    let scope = kAudioDevicePropertyScopeOutput
    func set(_ value: Float) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
        var level = value
        return AudioObjectSetPropertyData(device, &address, 0, nil, 4, &level) == noErr
    }
    var original: Float = 0
    guard read(device, selector, &original, scope: scope), original > 0, set(original * 0.5) else { return nil }
    return {
        var current: Float = 0
        // Respect manual volume changes during recording.
        if read(device, selector, &current, scope: scope), abs(current - original * 0.5) < 0.001 {
            _ = set(original)
        }
    }
}

private func streams(_ device: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> [UInt32] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                             mScope: scope, mElement: 0)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return [] }
    return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).map(\.mNumberChannels)
}

@available(macOS 14.2, *)
private func install(on route: OutputRoute) -> PlaybackGraph? {
    let output = route.device
    var uidRef: Unmanaged<CFString>?
    guard read(output, kAudioDevicePropertyDeviceUID, &uidRef), let uidRef else { return nil }
    let uid = uidRef.takeRetainedValue() as String
    var pid = getpid()
    var own: AudioObjectID = 0
    var size = UInt32(MemoryLayout.size(ofValue: own))
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 4, &pid,
                                     &size, &own) == noErr, own != 0 else { return nil }

    // Restrict the tap to this output so a route change cannot send sound to the old device.
    let description = CATapDescription(excludingProcesses: [own], deviceUID: uid, stream: 0)
    description.name = "Dictate Lowpass filter"
    description.isPrivate = true
    description.muteBehavior = .mutedWhenTapped
    var tap: AudioObjectID = 0
    guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { return nil }
    var aggregate: AudioDeviceID = 0
    var proc: AudioDeviceIOProcID?
    func cleanup() {
        if let proc {
            AudioDeviceDestroyIOProcID(aggregate, proc)
        }
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
        AudioHardwareDestroyProcessTap(tap)
    }

    let config: [String: Any] = [
        kAudioAggregateDeviceNameKey: "Dictate Lowpass filter",
        kAudioAggregateDeviceUIDKey: UUID().uuidString,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceMainSubDeviceKey: uid,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]]
    ]
    var format = AudioStreamBasicDescription()
    let expectedInputs = streams(output, kAudioObjectPropertyScopeInput) + [2]
    guard read(tap, kAudioTapPropertyFormat, &format), format.mSampleRate > 0,
          format.mChannelsPerFrame == 2, format.mBitsPerChannel == 32,
          format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
          AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate) == noErr,
          streams(aggregate, kAudioObjectPropertyScopeOutput).first == 2,
          streams(aggregate, kAudioObjectPropertyScopeInput) == expectedInputs else {
        cleanup()
        return nil
    }

    // The tap is appended after any physical input streams. Never monitor the microphone.
    let inputCount = expectedInputs.count
    let initial = BassFilter(rate: format.mSampleRate)
    var left = initial
    var right = left
    let result = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, _, output, _ in
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        guard inputs.count == inputCount, let source = inputs.last, let target = outputs.first,
              source.mNumberChannels == 2, target.mNumberChannels == 2,
              let src = source.mData?.assumingMemoryBound(to: Float.self),
              let dst = target.mData?.assumingMemoryBound(to: Float.self) else { return }
        let frames = Int(min(source.mDataByteSize, target.mDataByteSize)) / 8
        for i in 0..<frames {
            dst[2*i] = left.process(src[2*i])
            dst[2*i+1] = right.process(src[2*i+1])
        }
    }
    guard result == noErr, let proc else {
        cleanup()
        return nil
    }
    return PlaybackGraph(route: route, start: {
        // Clear the previous session's filter history before IO resumes.
        left = initial
        right = initial
        return AudioDeviceStart(aggregate, proc) == noErr
    }, stop: {
        AudioDeviceStop(aggregate, proc) == noErr
    }, destroy: cleanup)
}
