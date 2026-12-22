import OSLog

// Unified logging supplies timestamps. Never log window, device or transcript data.
let captureLog = Logger(subsystem: "local.dictate.scribe", category: "CaptureLifecycle")

actor OCRGate {
    static let shared = OCRGate()
    private var busy = false

    // Cancellation doesn't necessarily interrupt ScreenCaptureKit or Vision.
    // Skip optional OCR rather than queue a stale screenshot or block dictation.
    func run(_ operation: @Sendable () async throws -> String?) async throws -> String? {
        try Task.checkCancellation()
        guard !busy else {
            captureLog.notice("OCR skipped: previous request still running")
            return nil
        }
        busy = true
        captureLog.notice("OCR started")
        defer {
            busy = false
            captureLog.notice("OCR finished")
        }
        let result = try await operation()
        try Task.checkCancellation()
        return result
    }
}
