//
//  GatewayClient.swift
//  muesli
//
//  Client for the muesli gateway (docs/gateway-api.md, v1). Meeting chunks
//  are uploaded as 16 kHz mono 16-bit WAV and come back as timed sentences;
//  nothing is transcribed on this Mac. The client owns the contract's retry
//  rule (429/502/503 with backoff, honouring Retry-After); what happens to a
//  chunk that still fails is MeetingSession's job.
//
//  v1.1 adds the refine jobs (Nemotron on the transcription server, after the meeting):
//  `createRefineJob`, `refineJob` and `cancelRefineJob` are single requests; the waiting,
//  polling and retrying around them is NemotronRefiner's.
//
//  v1.2 adds the shared project list: `projects` and `addProject`, single
//  short requests; ProjectStore decides when to send them.
//
//  v1.3 adds the recap jobs (notes on the finished transcript, by a language
//  model behind the gateway): `createRecapJob`, `recapJob` and
//  `cancelRecapJob`, single requests like the refine ones; MeetingRecapper
//  owns the waiting.
//

import Foundation

nonisolated struct AlignedSentence: Sendable, Equatable {
    var text: String
    /// Seconds from the start of the uploaded chunk.
    var start: Double
    var end: Double
}

nonisolated struct GatewayConfig: Sendable, Equatable {
    var baseURL: URL
    var apiKey: String

    /// Nil when the URL is unusable or the key is empty. Plain http is only
    /// accepted for loopback hosts (local development against the gateway):
    /// the key travels in a header and must never cross a network in clear.
    init?(urlString: String, apiKey: String) {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let url = Self.validatedURL(urlString) else { return nil }
        baseURL = url
        self.apiKey = key
    }

    static func validatedURL(_ string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let host = url.host(), !host.isEmpty,
              let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "https":
            return url
        case "http":
            return ["localhost", "127.0.0.1", "::1"].contains(host.lowercased()) ? url : nil
        default:
            return nil
        }
    }
}

nonisolated enum GatewayError: Error, Equatable, Sendable {
    /// No usable gateway URL or no API key in Settings.
    case notConfigured
    /// 401: missing, unknown or revoked key.
    case unauthorized
    /// 413: `too_large` or `too_long`.
    case tooLarge(reason: String)
    /// 415: not a WAV in the contract's format.
    case unsupportedAudio
    /// 429, with Retry-After in seconds when the gateway sent one.
    case rateLimited(retryAfter: TimeInterval?)
    /// 502 / 503: the transcription server or the tunnel is down, or timed out.
    case upstream(status: Int, retryAfter: TimeInterval?)
    /// Any other non-200 status.
    case http(status: Int)
    /// The request never got an HTTP answer (offline, DNS, timeout…).
    case transport(String)
    /// 200 with a body that is not the contract's JSON.
    case badResponse

    /// Worth sending the same request again. Transport errors count: a
    /// laptop changing Wi-Fi mid-meeting should not cost a chunk.
    var isRetryable: Bool {
        switch self {
        case .rateLimited, .upstream, .transport: true
        default: false
        }
    }

    var retryAfter: TimeInterval? {
        switch self {
        case .rateLimited(let after): after
        case .upstream(_, let after): after
        default: nil
        }
    }

    /// Short text for the HUD and the Settings status row.
    var userMessage: String {
        switch self {
        case .notConfigured: "set the gateway URL and API key in Settings"
        case .unauthorized: "API key rejected — check it in Settings"
        case .tooLarge(let reason): "audio rejected (\(reason))"
        case .unsupportedAudio: "audio format rejected"
        case .rateLimited: "rate limited — try again shortly"
        case .upstream(let status, _): "transcription server unavailable (\(status))"
        case .http(let status): "gateway error (\(status))"
        case .transport(let message): "cannot reach the gateway · \(message)"
        case .badResponse: "unexpected gateway response"
        }
    }
}

nonisolated struct GatewayTranscript: Sendable, Equatable {
    var sentences: [AlignedSentence]
    var model: String?
}

/// One word of a finished refine job. Times are seconds from the start of
/// the uploaded window; `speaker` is Nemotron's window-local speaker id.
nonisolated struct RefineJobWord: Sendable, Equatable {
    var start: Double
    var end: Double
    var text: String
    var speaker: String
}

/// A stretch the server left out of a window (it still looped in pieces).
nonisolated struct RefineJobSkip: Sendable, Equatable {
    var start: Double
    var end: Double
    var reason: String
}

nonisolated struct RefineJobResult: Sendable, Equatable {
    var model: String?
    var text: String
    var words: [RefineJobWord]
    var skipped: [RefineJobSkip]
}

nonisolated enum RefineJobState: Sendable, Equatable {
    case queued(position: Int?)
    case running
    case done(RefineJobResult)
    /// `model_error`, `timeout` or `upstream_unavailable`.
    case failed(reason: String)
}

/// The answer to creating or polling a refine job. `retryAfter` is the
/// gateway's Retry-After: seconds until a poll makes sense.
nonisolated struct RefineJobStatus: Sendable, Equatable {
    var state: RefineJobState
    var retryAfter: TimeInterval?
}

nonisolated struct RefineJobTicket: Sendable, Equatable {
    var id: String
    var retryAfter: TimeInterval?
}

/// A finished recap job: Markdown for the top of the transcript.
nonisolated struct RecapJobResult: Sendable, Equatable {
    var markdown: String
    /// The transcript was longer than the model reads; the recap is made
    /// from its start, middle and end.
    var truncated: Bool
}

nonisolated enum RecapJobState: Sendable, Equatable {
    case queued(position: Int?)
    case running
    case done(RecapJobResult)
    /// `model_error`, `timeout` or `upstream_unavailable`.
    case failed(reason: String)
}

nonisolated struct RecapJobStatus: Sendable, Equatable {
    var state: RecapJobState
    var retryAfter: TimeInterval?
}

nonisolated struct RecapJobTicket: Sendable, Equatable {
    var id: String
    var retryAfter: TimeInterval?
}

nonisolated struct GatewayHealth: Sendable, Equatable {
    var ok: Bool
    /// "up" or "down": whether the gateway can reach the transcription server.
    var upstream: String
}

nonisolated struct GatewayRetryPolicy: Sendable, Equatable {
    /// Total tries per request, the first one included.
    var maxAttempts = 5
    var baseDelay: TimeInterval = 1
    var maxDelay: TimeInterval = 30
    /// Cap on an honoured Retry-After, so a bad header cannot park a chunk
    /// for an hour; the chunk is then marked failed and retried at finalize.
    var maxRetryAfter: TimeInterval = 60

    static let live = GatewayRetryPolicy()
    /// One try, no waiting: used while the gateway is known to be down.
    static let single = GatewayRetryPolicy(maxAttempts: 1)

    /// Wait before retry number `retry` (1 = after the first failure).
    func delay(retry: Int, retryAfter: TimeInterval?) -> TimeInterval {
        if let retryAfter { return min(max(0, retryAfter), maxRetryAfter) }
        let exponential = baseDelay * pow(2, Double(max(0, retry - 1)))
        return min(exponential, maxDelay)
    }
}

nonisolated final class GatewayClient: Sendable {
    typealias Sleep = @Sendable (TimeInterval) async throws -> Void

    private let session: URLSession
    /// For the refine uploads: one 20-minute window is up to 38 MB, which a
    /// slow uplink cannot send inside the live session's 120 s.
    private let uploadSession: URLSession
    private let sleep: Sleep

    /// `session` and `sleep` are injectable so tests run against a fake
    /// URLProtocol without waiting out real backoff. A given session is used
    /// for every request.
    init(session: URLSession? = nil,
         sleep: @escaping Sleep = { try await Task.sleep(for: .seconds($0)) }) {
        self.session = session ?? GatewayClient.makeSession()
        self.uploadSession = session ?? GatewayClient.makeSession(resourceTimeout: 900)
        self.sleep = sleep
    }

    /// No cache, no cookies, no credential storage: the gateway stores
    /// nothing about a meeting and neither does the HTTP layer here.
    static func makeSession(resourceTimeout: TimeInterval = 120) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        // A 30 s chunk takes the transcription server a few seconds; a gateway that stays silent
        // for 45 s is treated as down (retried, then marked and retried at
        // finalize) rather than holding the queue of chunks behind it.
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: config)
    }

    /// POST /v1/transcribe. Retries 429/502/503 (and transport failures)
    /// per `policy`; throws the last error once attempts run out, and throws
    /// every other error (401, 413, 415…) at once.
    func transcribe(wav: Data, language: String? = nil, config: GatewayConfig,
                    policy: GatewayRetryPolicy = .live) async throws -> GatewayTranscript {
        var url = config.baseURL.appending(path: "v1/transcribe")
        if let language, !language.isEmpty {
            url.append(queryItems: [URLQueryItem(name: "language", value: language)])
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")

        var attempt = 1
        while true {
            do {
                let data = try await send(request, body: wav)
                return try Self.decodeTranscript(data)
            } catch let error as GatewayError {
                guard error.isRetryable, attempt < policy.maxAttempts else { throw error }
                try await sleep(policy.delay(retry: attempt, retryAfter: error.retryAfter))
                attempt += 1
            }
        }
    }

    /// GET /v1/health: Settings' "Test connection". Never retried.
    func health(config: GatewayConfig) async throws -> GatewayHealth {
        var request = URLRequest(url: config.baseURL.appending(path: "v1/health"))
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        let data = try await send(request, body: nil)
        struct Body: Decodable { var ok: Bool; var upstream: String? }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else {
            throw GatewayError.badResponse
        }
        return GatewayHealth(ok: body.ok, upstream: body.upstream ?? "unknown")
    }

    // MARK: - Refine jobs (v1.1)

    /// POST /v1/refine/jobs: upload the mixdown of one window. One request,
    /// no retry here. Errors map as for `transcribe` (429 `.rateLimited`,
    /// 503 `.upstream`, 413, 415, 401…).
    func createRefineJob(wav: Data, language: String? = nil,
                         config: GatewayConfig) async throws -> RefineJobTicket {
        var url = config.baseURL.appending(path: "v1/refine/jobs")
        if let language, !language.isEmpty {
            url.append(queryItems: [URLQueryItem(name: "language", value: language)])
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        let (data, http) = try await exchange(request, body: wav, session: uploadSession,
                                              accepting: [200, 202])
        struct Body: Decodable { var job: String }
        guard let body = try? JSONDecoder().decode(Body.self, from: data), !body.job.isEmpty else {
            throw GatewayError.badResponse
        }
        return RefineJobTicket(id: body.job, retryAfter: Self.retryAfter(http))
    }

    /// GET /v1/refine/jobs/{id}: one poll, no retry here. An unknown,
    /// expired or foreign id is `.http(status: 404)`.
    func refineJob(id: String, config: GatewayConfig) async throws -> RefineJobStatus {
        let url = config.baseURL.appending(path: "v1/refine/jobs").appending(component: id)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        let (data, http) = try await exchange(request, body: nil, session: session, accepting: [200])
        return RefineJobStatus(state: try Self.decodeRefineJob(data), retryAfter: Self.retryAfter(http))
    }

    /// DELETE /v1/refine/jobs/{id}: give a job up (cancels it when queued,
    /// abandons it when running) so it stops counting toward the key's
    /// unfetched jobs. One short try; the caller treats it as best effort.
    func cancelRefineJob(id: String, config: GatewayConfig) async throws {
        let url = config.baseURL.appending(path: "v1/refine/jobs").appending(component: id)
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 5
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        _ = try await exchange(request, body: nil, session: session, accepting: [200, 204])
    }

    // MARK: - Recap jobs (v1.3)

    /// POST /v1/recap/jobs: send the finished transcript for a recap. One
    /// request, no retry here. The gateway writes the prompt; this sends the
    /// text and what the meeting is called. A gateway without a recap
    /// service answers `.http(status: 404)`.
    func createRecapJob(transcript: String, title: String? = nil, project: String? = nil,
                        language: String? = nil, config: GatewayConfig) async throws -> RecapJobTicket {
        var request = URLRequest(url: config.baseURL.appending(path: "v1/recap/jobs"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        var fields = ["transcript": transcript]
        if let title, !title.isEmpty { fields["title"] = title }
        if let project, !project.isEmpty { fields["project"] = project }
        if let language, !language.isEmpty { fields["language"] = language }
        let body = try JSONEncoder().encode(fields)
        let (data, http) = try await exchange(request, body: body, session: session,
                                              accepting: [200, 202])
        struct Body: Decodable { var job: String }
        guard let answer = try? JSONDecoder().decode(Body.self, from: data), !answer.job.isEmpty else {
            throw GatewayError.badResponse
        }
        return RecapJobTicket(id: answer.job, retryAfter: Self.retryAfter(http))
    }

    /// GET /v1/recap/jobs/{id}: one poll, no retry here. An unknown, expired
    /// or foreign id is `.http(status: 404)`.
    func recapJob(id: String, config: GatewayConfig) async throws -> RecapJobStatus {
        let url = config.baseURL.appending(path: "v1/recap/jobs").appending(component: id)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        let (data, http) = try await exchange(request, body: nil, session: session, accepting: [200])
        return RecapJobStatus(state: try Self.decodeRecapJob(data), retryAfter: Self.retryAfter(http))
    }

    /// DELETE /v1/recap/jobs/{id}: give a job up. One short try, best effort.
    func cancelRecapJob(id: String, config: GatewayConfig) async throws {
        let url = config.baseURL.appending(path: "v1/recap/jobs").appending(component: id)
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 5
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        _ = try await exchange(request, body: nil, session: session, accepting: [200, 204])
    }

    static func decodeRecapJob(_ data: Data) throws -> RecapJobState {
        struct Body: Decodable {
            var status: String
            var position: Int?
            var recap: String?
            var truncated: Bool?
            var error: String?
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else {
            throw GatewayError.badResponse
        }
        switch body.status {
        case "queued":
            return .queued(position: body.position)
        case "running":
            return .running
        case "failed":
            return .failed(reason: body.error ?? "unknown")
        case "done":
            // "done" without a recap is not an answer of the contract.
            guard let recap = body.recap,
                  !recap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw GatewayError.badResponse
            }
            return .done(RecapJobResult(markdown: recap, truncated: body.truncated ?? false))
        default:
            throw GatewayError.badResponse
        }
    }

    // MARK: - Projects (v1.2)

    /// GET /v1/projects: the shared list. One short try: the start prompt
    /// shows what it has and does not wait for this.
    func projects(config: GatewayConfig) async throws -> [String] {
        var request = URLRequest(url: config.baseURL.appending(path: "v1/projects"))
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        return try Self.decodeProjects(try await send(request, body: nil))
    }

    /// POST /v1/projects: add a name to the shared list (201), or learn that
    /// it is there already (200). Returns the list. One try. A name the
    /// gateway refuses is `.http(status: 400)`, a full list `.http(status: 409)`.
    func addProject(name: String, config: GatewayConfig) async throws -> [String] {
        var request = URLRequest(url: config.baseURL.appending(path: "v1/projects"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        let body = try JSONEncoder().encode(["name": name])
        let (data, _) = try await exchange(request, body: body, session: session,
                                           accepting: [200, 201])
        return try Self.decodeProjects(data)
    }

    static func decodeProjects(_ data: Data) throws -> [String] {
        struct Body: Decodable { var projects: [String] }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else {
            throw GatewayError.badResponse
        }
        return body.projects
    }

    static func decodeRefineJob(_ data: Data) throws -> RefineJobState {
        /// The speaker id is a string in the contract; a number is taken too.
        struct Speaker: Decodable {
            var value: String
            init(from decoder: Decoder) throws {
                let c = try decoder.singleValueContainer()
                if let s = try? c.decode(String.self) { value = s }
                else if let i = try? c.decode(Int.self) { value = String(i) }
                else { value = String(Int(try c.decode(Double.self))) }
            }
        }
        struct Word: Decodable { var start: Double; var end: Double; var text: String; var speaker: Speaker? }
        struct Skip: Decodable { var start: Double; var end: Double; var reason: String? }
        struct Body: Decodable {
            var status: String
            var position: Int?
            var model: String?
            var text: String?
            var words: [Word]?
            var skipped: [Skip]?
            var error: String?
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else {
            throw GatewayError.badResponse
        }
        switch body.status {
        case "queued":
            return .queued(position: body.position)
        case "running":
            return .running
        case "failed":
            return .failed(reason: body.error ?? "unknown")
        case "done":
            return .done(RefineJobResult(
                model: body.model,
                text: body.text ?? "",
                words: (body.words ?? []).map {
                    RefineJobWord(start: $0.start, end: $0.end, text: $0.text,
                                  speaker: $0.speaker?.value ?? "0")
                },
                skipped: (body.skipped ?? []).map {
                    RefineJobSkip(start: $0.start, end: $0.end, reason: $0.reason ?? "unknown")
                }))
        default:
            throw GatewayError.badResponse
        }
    }

    // MARK: - Wire

    private func send(_ request: URLRequest, body: Data?) async throws -> Data {
        try await exchange(request, body: body, session: session, accepting: [200]).0
    }

    private func exchange(_ request: URLRequest, body: Data?, session: URLSession,
                          accepting: Set<Int>) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            if let body {
                (data, response) = try await session.upload(for: request, from: body)
            } else {
                (data, response) = try await session.data(for: request)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // URLSession reports a cancelled task as URLError.cancelled: that
            // is the caller giving up, not the network failing.
            if Task.isCancelled { throw CancellationError() }
            throw GatewayError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw GatewayError.badResponse }
        if accepting.contains(http.statusCode) { return (data, http) }
        throw Self.error(status: http.statusCode, data: data,
                         retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }

    /// Retry-After of a successful answer, in seconds (nil when absent or
    /// not a non-negative number).
    static func retryAfter(_ http: HTTPURLResponse) -> TimeInterval? {
        http.value(forHTTPHeaderField: "Retry-After")
            .flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
            .flatMap { $0 >= 0 ? $0 : nil }
    }

    static func error(status: Int, data: Data, retryAfter header: String?) -> GatewayError {
        let retryAfter = header
            .flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
            .flatMap { $0 >= 0 ? $0 : nil }
        struct Body: Decodable { var error: String? }
        let code = (try? JSONDecoder().decode(Body.self, from: data))?.error
        switch status {
        case 401: return .unauthorized
        case 413: return .tooLarge(reason: code ?? "too_large")
        case 415: return .unsupportedAudio
        case 429: return .rateLimited(retryAfter: retryAfter)
        case 502, 503: return .upstream(status: status, retryAfter: retryAfter)
        default: return .http(status: status)
        }
    }

    /// Maps the 200 body to sentences exactly as the local Parakeet worker
    /// used to: trimmed, empty ones dropped, times left relative to the chunk
    /// start; a body with text but no sentences becomes one sentence spanning
    /// the chunk.
    static func decodeTranscript(_ data: Data) throws -> GatewayTranscript {
        struct Sentence: Decodable { var text: String; var start: Double; var end: Double }
        struct Body: Decodable {
            var text: String
            var sentences: [Sentence]?
            var duration: Double?
            var model: String?
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else {
            throw GatewayError.badResponse
        }
        var sentences = (body.sentences ?? []).compactMap { sentence -> AlignedSentence? in
            let text = sentence.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return AlignedSentence(text: text, start: sentence.start, end: sentence.end)
        }
        if sentences.isEmpty {
            let text = body.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                sentences = [AlignedSentence(text: text, start: 0, end: body.duration ?? 0)]
            }
        }
        return GatewayTranscript(sentences: sentences, model: body.model)
    }
}

/// 16 kHz mono 16-bit PCM WAV: the only body /v1/transcribe accepts.
nonisolated enum WAVEncoder {
    static func mono16(_ samples: [Float], sampleRate: Int = 16_000) -> Data {
        let dataBytes = UInt32(samples.count * 2)
        var d = Data(capacity: 44 + samples.count * 2)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1)                                   // PCM
        u16(1)                                   // mono
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2))              // byte rate
        u16(2)                                   // block align
        u16(16)                                  // bits per sample
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        let pcm = samples.map { Int16(max(-1, min(1, $0)) * 32_767).littleEndian }
        pcm.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        return d
    }
}
