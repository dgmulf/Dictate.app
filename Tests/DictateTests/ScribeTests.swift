import AVFoundation
import XCTest
@testable import Dictate

private enum Credentials {
    static func key(in folder: URL) -> String? {
        if let value = ProcessInfo.processInfo.environment["ELEVENLABS_API_KEY"], !value.isEmpty {
            return value
        }
        guard let file = try? String(contentsOf: folder.appendingPathComponent(".env"), encoding: .utf8)
        else { return nil }
        for line in file.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces) == "ELEVENLABS_API_KEY" else { continue }
            let value = parts[1].trimmingCharacters(in: CharacterSet.whitespaces.union(.init(charactersIn: "\"'")))
            return value.isEmpty ? nil : value
        }
        return nil
    }
}

final class ScribeTests: XCTestCase {
    @MainActor
    func testNoVerbatimFollowsSettingForBothCommitStrategies() {
        for automatic in [false, true] {
            for enabled in [false, true] {
                let url = Scribe.realtimeURL(automatic: automatic, noVerbatim: enabled)
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(items?.first { $0.name == "no_verbatim" }?.value, enabled ? "true" : nil)
                XCTAssertEqual(items?.first { $0.name == "commit_strategy" }?.value, automatic ? "turn_prediction" : "manual")
            }
        }
    }

    func testDisposableKeychainEntry() throws {
        let store = APIKeyStore(service: "local.dictate.tests." + UUID().uuidString)
        defer { try? store.remove() }
        XCTAssertNil(try store.read())
        try store.save("  test-one\n")
        XCTAssertEqual(try store.read(), "test-one")
        XCTAssertThrowsError(try store.save("ELEVENLABS_API_KEY=test"))
        XCTAssertEqual(try store.read(), "test-one")
        try store.save("test-two")
        XCTAssertEqual(try store.read(), "test-two")
        try store.remove()
        XCTAssertNil(try store.read())
    }
    @MainActor
    func testManualBufferAndCancel() {
        var pasted = [String]()
        for cancel in [true, false] {
            let client = Scribe(key: "offline", automatic: false) { event in
                if case .segment(let text) = event { pasted.append(text) }
            }
            client.receive(ServerEvent(message_type: "committed_transcript", text: "First"))
            client.receive(ServerEvent(message_type: "committed_transcript", text: "part."))
            XCTAssertTrue(pasted.isEmpty)
            if cancel { client.cancel() } else { client.close(nil) }
        }
        XCTAssertEqual(pasted, ["First part."])
    }

    @MainActor
    func testAutomaticKeepsPastedTurnsOnCancel() {
        var pasted = [String]()
        let client = Scribe(key: "offline", automatic: true) { event in
            if case .segment(let text) = event { pasted.append(text) }
        }
        client.receive(ServerEvent(message_type: "committed_transcript", text: "Done."))
        client.receive(ServerEvent(message_type: "partial_transcript", text: "Discard this"))
        client.cancel()
        XCTAssertEqual(pasted, ["Done."])
    }

    @MainActor
    func testManualFinalCommitDeliversImmediately() {
        var pasted = [String]()
        let client = Scribe(key: "offline", automatic: false) { event in
            if case .segment(let text) = event { pasted.append(text) }
        }
        client.receive(ServerEvent(message_type: "session_started"))
        client.finish(tail: Data(count: 1600))
        client.receive(ServerEvent(message_type: "partial_transcript", text: "Draft"))
        XCTAssertTrue(pasted.isEmpty)
        client.receive(ServerEvent(message_type: "committed_transcript", text: "Final."))
        XCTAssertEqual(pasted, ["Final."])
    }

    func testFrames() throws {
        func fields(_ frame: Frame) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(frame)) as? [String: Any])
        }
        let data = Data([1, 0, 2, 0])
        let message = try fields(.audio(data, commit: true))
        XCTAssertNil(message["previous_text"])
        let first = try fields(.audio(data, commit: true, previousText: "I think we should "))
        XCTAssertEqual(first["previous_text"] as? String, "I think we should ")
        XCTAssertEqual(message["audio_base_64"] as? String, data.base64EncodedString())
        XCTAssertEqual(message["commit"] as? Bool, true)
        XCTAssertEqual(message["sample_rate"] as? Int, 16000)
        XCTAssertEqual(message["message_type"] as? String, "input_audio_chunk")
        XCTAssertEqual(try fields(.audio(data, commit: false))["commit"] as? Bool, false)
        let update = try fields(.terms(["Raycast", "Scribe"]))
        XCTAssertEqual(update["message_type"] as? String, "update_keyterms")
        XCTAssertEqual(update["keyterms"] as? [String], ["Raycast", "Scribe"])
    }

    // Explicit opt-in only. Never opens the microphone, reads the screen or pastes.
    @MainActor
    func testLive() async throws {
        guard ProcessInfo.processInfo.environment["DICTATE_LIVE_TEST"] == "1" else {
            throw XCTSkip("Requires explicit opt-in to use ElevenLabs credits.")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let key = try XCTUnwrap(Credentials.key(in: root))
        let first = try speech("The first color is purple.")
        let second = try speech("The second color is yellow.")
        let done = expectation(description: "Final commit")
        let automatic = expectation(description: "Automatic turn")
        var segments = [String]()
        var accepted = false
        var stopped = false
        let client = Scribe(key: key) { event in
            switch event {
            case .connected(let config):
                print("Connected:", config?.model_id ?? "-", config?.commit_strategy ?? "-")
            case .terms(let count):
                accepted = count == 2
            case .segment(let text):
                print(stopped ? "Manual:" : "Automatic:", text)
                segments.append(text)
                if segments.count == 1 { automatic.fulfill() }
            case .warning(let issue): XCTFail(issue)
            case .ended(let error):
                if let error { XCTFail(error) }
                done.fulfill()
            }
        }
        client.start()
        defer { client.close(nil) }
        client.update(["Raycast", "ElevenLabs"])
        func stream(_ pcm: Data) async throws {
            for i in stride(from: 0, to: pcm.count, by: 3200) {
                client.audio(pcm.subdata(in: i..<min(i + 3200, pcm.count)))
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try await stream(first + Data(count: 70400))
        await fulfillment(of: [automatic], timeout: 4)
        XCTAssertTrue(accepted)
        XCTAssertTrue(segments.first?.lowercased().contains("purple") == true)
        try await stream(second.dropLast(1600))
        stopped = true
        client.finish(tail: Data(second.suffix(1600)))
        await fulfillment(of: [done], timeout: 14)
        XCTAssertEqual(segments.count, 2)
        XCTAssertTrue(segments.last?.lowercased().contains("yellow") == true)
    }

    @MainActor
    func testLiveManualLatency() async throws {
        guard ProcessInfo.processInfo.environment["DICTATE_LIVE_TEST"] == "1" else {
            throw XCTSkip("Requires explicit opt-in to use ElevenLabs credits.")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let key = try XCTUnwrap(Credentials.key(in: root))
        let pcm = try speech("The second color is yellow.")
        let done = expectation(description: "Manual session ended")
        var stopped: ContinuousClock.Instant?
        var output = [String]()
        let client = Scribe(key: key, automatic: false) { event in
            switch event {
            case .segment(let text):
                guard let stopped else { return XCTFail("Pasted before stop") }
                print("Stop to paste callback:", stopped.duration(to: .now))
                output.append(text)
            case .ended(let error):
                XCTAssertNil(error)
                done.fulfill()
            default: break
            }
        }
        client.start(waitForTerms: true)
        defer { client.cancel() }
        client.update(["ElevenLabs"])
        client.releaseAudio()
        var remaining = pcm[...]
        while remaining.count > 2560 {
            client.audio(Data(remaining.prefix(2560)))
            remaining = remaining.dropFirst(2560)
            try await Task.sleep(for: .milliseconds(80))
        }
        stopped = .now
        client.finish(tail: Data(remaining))
        await fulfillment(of: [done], timeout: 14)
        XCTAssertEqual(output.count, 1)
        XCTAssertTrue(output.first?.lowercased().contains("yellow") == true)
    }

    private func speech(_ phrase: String) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", "Samantha", "-o", url.path, "--file-format=WAVE", "--data-format=LEI16@16000", phrase]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let count = Int(buffer.frameLength) * 2
        XCTAssertTrue((3200...112000).contains(count))
        return Data(bytes: try XCTUnwrap(buffer.int16ChannelData?[0]), count: min(count, 112000))
    }
}
