import Foundation

// Runs on the microphone queue. Only the detector hears filtered audio.
struct SilenceGate {
    private var detector = SpeechBandDetector()
    private var recent: [Data] = []
    private var remaining = 5 // Start the stream with 400 ms, even on a quiet mic.
    private var skipped = 0
    private let trailingChunks: Int

    init(automatic: Bool) {
        // Turn prediction needs to hear the pause. Manual commits only need
        // enough room for soft word endings and ordinary gaps between words.
        trailingChunks = automatic ? 40 : 8
    }

    mutating func push(_ chunk: Data, emit: (Data) -> Void) {
        if detector.active(chunk) {
            flush(emit: emit)
            remaining = trailingChunks
            emit(chunk)
        } else if remaining > 0 {
            remaining -= 1
            emit(chunk)
        } else {
            recent.append(chunk)
            guard recent.count > 3 else { return } // 240 ms before the next onset
            let oldest = recent.removeFirst()
            skipped += 1
            // Avoid a completely idle socket during long pauses.
            if skipped == 60 {
                emit(oldest)
                skipped = 0
            }
        }
    }

    mutating func flush(emit: (Data) -> Void) {
        recent.forEach(emit)
        recent.removeAll(keepingCapacity: true)
        skipped = 0
    }
}

private struct SpeechBandDetector {
    // Sixth-order Butterworth high-pass, well above the lowpass filter's 280 Hz cutoff.
    private var lowQ = HighPass(q: 0.517638)
    private var midQ = HighPass(q: 0.707107)
    private var highQ = HighPass(q: 1.931852)

    mutating func active(_ chunk: Data) -> Bool {
        chunk.withUnsafeBytes { bytes in
            var hits = 0
            var power = 0.0
            var total = 0.0
            for (i, sample) in bytes.bindMemory(to: Int16.self).enumerated() {
                let x = Double(sample)
                let y = highQ.process(midQ.process(lowQ.process(x)))
                power += y * y
                total += x * x
                // Require two 10 ms windows above -56 dBFS and at least
                // 3% of the input RMS, so loud bass and single clicks don't open it.
                if (i + 1) % 160 == 0 {
                    if power > 160 * 52 * 52 && power > total * 0.0009 { hits += 1 }
                    power = 0
                    total = 0
                }
            }
            return hits >= 2
        }
    }
}

private struct HighPass {
    private let b, a1, a2: Double
    private var z1 = 0.0, z2 = 0.0

    init(q: Double) {
        let omega = 2 * Double.pi * 700 / 16000
        let alpha = sin(omega) / (2 * q)
        b = (1 + cos(omega)) / (2 * (1 + alpha))
        a1 = -2 * cos(omega) / (1 + alpha)
        a2 = (1 - alpha) / (1 + alpha)
    }

    mutating func process(_ x: Double) -> Double {
        let y = b * x + z1
        z1 = -2 * b * x - a1 * y + z2
        z2 = b * x - a2 * y
        return y
    }
}
