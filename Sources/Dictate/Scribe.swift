import Foundation


enum Frame: Encodable {
    case audio(Data, commit: Bool, previousText: String? = nil)
    case terms([String])

    private enum Keys: String, CodingKey {
        case message_type, audio_base_64, sample_rate, commit, keyterms, previous_text
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        switch self {
        case .audio(let data, let commit, let previousText):
            try fields.encodeIfPresent(previousText, forKey: .previous_text)
            try fields.encode("input_audio_chunk", forKey: .message_type)
            try fields.encode(data, forKey: .audio_base_64)
            try fields.encode(16000, forKey: .sample_rate)
            try fields.encode(commit, forKey: .commit)
        case .terms(let terms):
            try fields.encode("update_keyterms", forKey: .message_type)
            try fields.encode(terms, forKey: .keyterms)
        }
    }
}

struct ServerEvent: Decodable {
    let message_type: String
    var text: String?
    var keyterm_count: Int?
    var reason: String?
    var config: Config?

    struct Config: Decodable {
        var model_id: String?
        var commit_strategy: String?
    }
}

struct TurnBuffer {
    private(set) var text = ""
    mutating func append(_ segment: String) {
        text += PasteQueue.formatted(segment, continuing: !text.isEmpty)
    }
}

// The main actor is the single ordering point for microphone buffers, context and stop.
@MainActor
final class Scribe {
    enum Event {
        case connected(ServerEvent.Config?)
        case terms(Int)
        case warning(String)
        case segment(String)
        case ended(String?)
    }

    private let socket: URLSessionWebSocketTask
    private let session = URLSession(configuration: .ephemeral)
    private let report: (Event) -> Void
    private var queue: [Frame] = []
    private var ready = false
    private var sending = false
    private var stopping = false
    private var finalSent = false
    private var closed = false
    private var deadline: Task<Void, Never>?
    private var settle: Task<Void, Never>?
    private var receivedFinal = false
    private let automatic: Bool
    private var transcript = TurnBuffer()
    private var holdingAudio = false
    private var sentAudio = false
    private var previousText: String?
    private var bytesSinceCommit = 0
    private var updates = [(terms: [String], late: Bool)]()
    var onAccepted: (([String], Bool) -> Void)?
    var onPreviousTextSent: ((String) -> Void)?

    static func realtimeURL(automatic: Bool, noVerbatim: Bool) -> URL {
        let strategy = automatic ? "turn_prediction" : "manual"
        let url = URL(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime?model_id=scribe_v3_live&audio_format=pcm_16000&commit_strategy=\(strategy)")!
        return noVerbatim ? url.appending(queryItems: [URLQueryItem(name: "no_verbatim", value: "true")]) : url
    }

    init(key: String, automatic: Bool = true, noVerbatim: Bool = false, report: @escaping (Event) -> Void) {
        self.automatic = automatic
        let url = Self.realtimeURL(automatic: automatic, noVerbatim: noVerbatim)
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        socket = session.webSocketTask(with: request)
        self.report = report
    }

    func releaseAudio() {
        holdingAudio = false
        pump()
    }

    func start(waitForTerms: Bool = false, previousText: String? = nil) {
        self.previousText = previousText
        // Keyterms sent after audio starts do not affect that first segment.
        if waitForTerms {
            holdingAudio = true
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1200))
                self?.releaseAudio()
            }
        }
        socket.resume()
        timeout("Could not connect to ElevenLabs.", after: 12)
        Task { [weak self, socket] in
            do {
                while true {
                    let message = try await socket.receive()
                    let bytes: Data
                    switch message {
                    case .string(let string): bytes = Data(string.utf8)
                    case .data(let data): bytes = data
                    @unknown default: continue
                    }
                    let event = try JSONDecoder().decode(ServerEvent.self, from: bytes)
                    guard let self, !self.closed else { return }
                    self.receive(event)
                }
            } catch {
                self?.close("Scribe: " + error.localizedDescription)
            }
        }
    }

    func audio(_ pcm: Data) {
        guard !closed, !stopping, !pcm.isEmpty else { return }
        guard queue.count < 180 else { return close("Network too slow. Dictation stopped.") }
        queue.append(.audio(pcm, commit: false))
        pump()
    }

    func update(_ terms: [String]) {
        guard !closed, !stopping else { return }
        // Replacements are cumulative. Prioritize them over audio still queued locally.
        queue.removeAll { if case .terms = $0 { return true }; return false }
        queue.insert(.terms(terms), at: 0)
        pump()
    }

    func finish(tail: Data) {
        guard !stopping, !closed else { return }
        stopping = true
        holdingAudio = false
        queue.append(.audio(tail.isEmpty ? Data(count: 1600) : tail, commit: true))
        timeout("Timed out waiting for the final transcript.", after: 12)
        pump()
    }

    private func pump() {
        guard ready, !sending, !closed, !queue.isEmpty else { return }
        if holdingAudio, case .audio = queue[0] { return }
        sending = true
        var frame = queue.removeFirst()
        switch frame {
        case .terms(let list): updates.append((list, sentAudio))
        case .audio(let pcm, let commit, _):
            if let previousText {
                frame = .audio(pcm, commit: commit, previousText: previousText)
                self.previousText = nil
            }
            if commit { finalSent = true }
            sentAudio = true
            bytesSinceCommit += pcm.count
        }
        Task {
            guard !closed else { return }
            do {
                let bytes = try JSONEncoder().encode(frame)
                try await socket.send(.string(String(decoding: bytes, as: UTF8.self)))
                if case .audio(_, _, let text?) = frame { onPreviousTextSent?(text) }
                sending = false
                pump()
            } catch {
                close("Scribe: " + error.localizedDescription)
            }
        }
    }

    func receive(_ event: ServerEvent) {
        switch event.message_type {
        case "session_started":
            ready = true
            if !stopping { deadline?.cancel() }
            report(.connected(event.config))
            pump()
        case "keyterms_updated":
            if !updates.isEmpty {
                let update = updates.removeFirst()
                onAccepted?(update.terms, update.late)
            }
            report(.terms(event.keyterm_count ?? 0))
        case "keyterms_update_rejected":
            if !updates.isEmpty { updates.removeFirst() }
            report(.warning("Keyterms rejected: " + (event.reason ?? "invalid list")))
        case "committed_transcript":
            let text = (event.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                if automatic { report(.segment(text)) }
                else { transcript.append(text) }
            }
            // Scribe can force a split around 36s even in manual mode. Only
            // drain for a racing commit when that split or turn prediction
            // is possible. PCM is mono, 16 kHz, 2 bytes per sample.
            let mayHaveRacingCommit = automatic || bytesSinceCommit >= 30 * 16000 * 2
            bytesSinceCommit = 0
            if finalSent {
                if !mayHaveRacingCommit { return close(nil) }
                receivedFinal = true
                settle?.cancel()
                settle = Task {
                    do { try await Task.sleep(for: .milliseconds(1250)) } catch { return }
                    close(nil)
                }
            }
        case "partial_transcript":
            if finalSent, !(event.text ?? "").isEmpty {
                settle?.cancel()
                receivedFinal = false
            }
        case "auth_error", "invalid_api_key": close("Check your ElevenLabs API key.")
        case "quota_exceeded": close("ElevenLabs credits exhausted.")
        case "commit_throttled", "insufficient_audio_activity":
            close(receivedFinal ? nil : "Scribe: " + event.message_type)
        case "error", "rate_limited", "invalid_request", "unaccepted_terms", "input_error",
             "transcriber_error", "transcriber_connection_error", "resource_exhausted",
             "session_time_limit_exceeded", "queue_overflow", "chunk_size_exceeded",
             "insufficient_credits", "no_valid_api_key":
            close("Scribe: " + event.message_type.replacingOccurrences(of: "_", with: " "))
        default: break
        }
    }

    private func timeout(_ message: String, after seconds: Int) {
        deadline?.cancel()
        deadline = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            close(receivedFinal ? nil : message)
        }
    }

    func cancel() {
        transcript = TurnBuffer()
        close(nil)
    }

    func close(_ error: String?) {
        guard !closed else { return }
        closed = true
        deadline?.cancel()
        settle?.cancel()
        socket.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
        if error == nil, !transcript.text.isEmpty { report(.segment(transcript.text)) }
        report(.ended(error))
    }
}
