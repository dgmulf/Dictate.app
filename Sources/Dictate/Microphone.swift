import AVFoundation

struct PCMBuffer {
    private var pending = Data()
    // 80 ms of mono signed little-endian PCM.
    static let chunkSize = 2560

    mutating func append(_ bytes: Data, emit: (Data) -> Void) {
        pending.append(bytes)
        while pending.count >= Self.chunkSize {
            emit(Data(pending.prefix(Self.chunkSize)))
            pending.removeFirst(Self.chunkSize)
        }
    }

    mutating func flush() -> Data {
        defer { pending = Data() }
        return pending
    }
}

final class Microphone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    enum Event {
        case chunk(Data)
        case tail(Data)
        case failed(String)
    }

    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external],
                                         mediaType: .audio, position: .unspecified).devices
    }

    private let queue: DispatchQueue
    private let capture = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let report: @MainActor (Event) -> Void
    private var buffer = PCMBuffer()
    private var gate: SilenceGate
    private var active = false
    private var lastBuffer = Date()
    private var watchdog: DispatchSourceTimer?

    init(automatic: Bool,
         queue: DispatchQueue = DispatchQueue(label: "Dictate.Microphone", qos: .userInitiated),
         report: @escaping @MainActor (Event) -> Void) {
        self.queue = queue
        gate = SilenceGate(automatic: automatic)
        self.report = report
    }

    private func send(_ event: Event) {
        DispatchQueue.main.async { [report] in report(event) }
    }

    func start(deviceID: String) {
        queue.async { [self] in
            let device = deviceID.isEmpty ? AVCaptureDevice.default(for: .audio)
                : Self.devices().first { $0.uniqueID == deviceID }
            guard let device else { return send(.failed("Selected microphone is unavailable.")) }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard capture.canAddInput(input) else { return send(.failed("Cannot open microphone.")) }
                capture.addInput(input)
                output.audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 16000,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
                guard capture.canAddOutput(output) else { return send(.failed("Cannot configure microphone.")) }
                capture.addOutput(output)
                output.setSampleBufferDelegate(self, queue: queue)
                captureLog.notice("Microphone starting")
                capture.startRunning()
                captureLog.notice("Microphone start returned")
                active = true
                lastBuffer = Date()
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 3, repeating: 1)
                timer.setEventHandler { [weak self] in
                    guard let self, Date().timeIntervalSince(self.lastBuffer) >= 3 else { return }
                    self.send(.failed("No microphone data. Check your input device."))
                    self.stop()
                }
                watchdog = timer
                timer.resume()
            } catch {
                send(.failed(error.localizedDescription))
            }
        }
    }

    // Queue completion even for redundant stops: cancellation or a network
    // error can arrive while a previous stopRunning() is still in progress.
    func stop(completion: (@MainActor () -> Void)? = nil) {
        queue.async { [self] in
            defer {
                if let completion { DispatchQueue.main.async { completion() } }
            }
            guard active else { return }
            captureLog.notice("Microphone stopping")
            active = false
            watchdog?.cancel()
            watchdog = nil
            output.setSampleBufferDelegate(nil, queue: nil)
            gate.flush { send(.chunk($0)) }
            send(.tail(buffer.flush()))
            capture.stopRunning()
            captureLog.notice("Microphone stopped")
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard active else { return }
        guard let format = sample.formatDescription?.audioStreamBasicDescription,
              format.mSampleRate == 16000, format.mChannelsPerFrame == 1,
              format.mBitsPerChannel == 16, format.mFormatID == kAudioFormatLinearPCM,
              let block = sample.dataBuffer else {
            send(.failed("Unsupported microphone format."))
            stop()
            return
        }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return }
        var bytes = Data(count: length)
        let status = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        guard status == noErr else { return }
        lastBuffer = Date()
        buffer.append(bytes) { chunk in
            gate.push(chunk) { send(.chunk($0)) }
        }
    }
}
