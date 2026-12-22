import XCTest
@testable import Dictate

final class CaptureLifecycleTests: XCTestCase {
    @MainActor
    func testRepeatedStopWaitsForCaptureQueueWithoutOpeningMic() async {
        let queue = DispatchQueue(label: "test.capture")
        let recorder = Microphone(automatic: false, queue: queue) { _ in
            XCTFail("No active session")
        }
        let drained = expectation(description: "teardown completed")
        let ready = expectation(description: "restart allowed")
        recorder.stop()
        queue.async { drained.fulfill() }
        recorder.stop { ready.fulfill() }
        await fulfillment(of: [drained, ready], timeout: 2, enforceOrder: true)
    }

    func testCancelledOCRRetainsSlotUntilUnderlyingWorkReturns() async throws {
        let gate = OCRGate()
        let (started, signal) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let first = Task {
            try await gate.run {
                await withCheckedContinuation { signal.yield($0) }
                return "stale"
            }
        }
        var iterator = started.makeAsyncIterator()
        let release = await iterator.next()
        first.cancel()
        let skipped = try await gate.run {
            XCTFail("Overlapping screenshot")
            return "unexpected"
        }
        XCTAssertNil(skipped)
        release?.resume()
        do {
            _ = try await first.value
            XCTFail("Cancelled OCR delivered stale text")
        } catch is CancellationError {}
        let next = try await gate.run { "new" }
        XCTAssertEqual(next, "new")
    }

    func testFailedOCRReleasesSlot() async throws {
        let gate = OCRGate()
        do {
            _ = try await gate.run { throw CocoaError(.userCancelled) }
            XCTFail("Expected failure")
        } catch is CocoaError {}
        let next = try await gate.run { "recovered" }
        XCTAssertEqual(next, "recovered")
    }
}
