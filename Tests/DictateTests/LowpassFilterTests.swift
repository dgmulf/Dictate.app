import XCTest
@testable import Dictate

final class LowpassFilterTests: XCTestCase {
    func testBassSurvivesWhileSpeechAndTrebleRecede() {
        for rate in [44100.0, 48000, 96000] {
            func gain(_ frequency: Double) -> Double {
                var filter = BassFilter(rate: rate)
                var energy = 0.0
                for frame in 0..<Int(rate / 5) {
                    let input = sin(2 * Double.pi * frequency * Double(frame) / rate)
                    let output = Double(filter.process(Float(input)))
                    if frame >= Int(rate / 10) { energy += output * output }
                }
                return sqrt(energy * 20 / rate)
            }
            XCTAssertEqual(gain(80), 0.51, accuracy: 0.02)
            XCTAssertLessThan(gain(1000), 0.05)
            XCTAssertLessThan(gain(4000), 0.004)
        }
    }
}
