import XCTest
@testable import Dictate

final class SilenceGateTests: XCTestCase {
    private let quiet = Data(count: PCMBuffer.chunkSize)

    private func pcm(_ signal: (Double) -> Double) -> Data {
        let samples = (0..<(PCMBuffer.chunkSize / 2)).map {
            Int16(signal(2 * .pi * Double($0) / 16000))
        }
        return samples.withUnsafeBytes { Data($0) }
    }

    private func stream(_ chunks: [Data], automatic: Bool = false) -> [Data] {
        var gate = SilenceGate(automatic: automatic)
        var result: [Data] = []
        for chunk in chunks { gate.push(chunk) { result.append($0) } }
        gate.flush { result.append($0) }
        return result
    }

    func testFilteredPlaybackDoesNotHoldGateOpen() {
        var filter = BassFilter(rate: 16000)
        let music = pcm { t in
            let bass = 0.4 * sin(100 * t) + 0.25 * sin(250 * t)
            return Double(filter.process(Float(bass + 0.05 * sin(1500 * t)))) * 32767
        }
        XCTAssertEqual(stream(Array(repeating: music, count: 50)).count, 8)
        XCTAssertEqual(stream(Array(repeating: quiet, count: 128)).count, 10)
    }

    func testQuietHarmonicsOverBassRestoreOriginalOnsetAndTail() {
        let voice = pcm { 3000 * sin(125 * $0) + 140 * sin(1000 * $0) }
        let pause = (1...20).map { level in pcm { _ in Double(level) } }
        let result = stream(pause + [voice] + pause)
        XCTAssertEqual(result, Array(pause.prefix(5)) + pause.suffix(3)
            + [voice] + pause.prefix(8) + pause.suffix(3))
    }

    func testTurnPredictionGetsLongerPauses() {
        let voice = pcm { 150 * sin(1200 * $0) }
        let chunks = [voice] + Array(repeating: quiet, count: 38) + [voice]
        XCTAssertEqual(stream(chunks, automatic: true), chunks)
        XCTAssertEqual(stream(chunks).count, 13)
    }
}
