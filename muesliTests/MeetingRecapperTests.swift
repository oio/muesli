//
//  MeetingRecapperTests.swift
//  muesliTests
//
//  The recap-jobs client against a fake gateway: docs/gateway-api.md,
//  "v1.3: recap jobs". Waits run on a fake clock.
//

import Foundation
import Testing
@testable import muesli

struct MeetingRecapperTests {
    private typealias Reply = StubURLProtocol.Reply

    private static let accepted = Reply.json(202, #"{"job":"job-1","status":"queued"}"#,
                                             headers: ["Retry-After": "10"])
    private static let markdown = "They agreed.\n\n### Decisions\n\n- Ship it"
    private static let done = Reply.json(
        200, #"{"status":"done","recap":"They agreed.\n\n### Decisions\n\n- Ship it","truncated":false}"#)
    /// Long enough to be worth a recap.
    private static let transcript = (1...12)
        .map { "[00:00:\(String(format: "%02d", $0))] You: this is line number \($0)." }
        .joined(separator: "\n\n")

    private func make(_ replies: [StubURLProtocol.Reply],
                      timing: MeetingRecapper.Timing = .init())
        -> (gw: FakeGateway, clock: FakeClock, recapper: MeetingRecapper) {
        let gw = FakeGateway(replies)
        let clock = FakeClock()
        let recapper = MeetingRecapper(client: gw.client, timing: timing,
                                       now: { clock.now }, sleep: { try clock.sleep($0) })
        return (gw, clock, recapper)
    }

    private func body(_ request: URLRequest) throws -> [String: String] {
        // URLProtocol hands an upload's body over as a stream.
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                data.append(buffer, count: read)
            }
        }
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    // MARK: 202 → poll → done

    @Test func sendsTheTranscriptPollsHonouringRetryAfterAndReturnsTheMarkdown() async throws {
        let (gw, clock, recapper) = make([
            Self.accepted,
            .json(200, #"{"status":"queued","position":2}"#, headers: ["Retry-After": "30"]),
            .json(200, #"{"status":"running"}"#, headers: ["Retry-After": "10"]),
            Self.done,
        ])
        let recap = try await recapper.recap(transcript: Self.transcript, title: "Budget call",
                                             project: "alpha", config: gw.config)
        #expect(recap == Self.markdown)
        #expect(clock.sleeps == [10, 30, 10])

        let requests = gw.requests
        #expect(requests.count == 4)
        #expect(requests[0].httpMethod == "POST")
        #expect(requests[0].url?.path() == "/v1/recap/jobs")
        #expect(requests[0].value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        // The text and what the meeting is called; no prompt, no model.
        #expect(try body(requests[0]) == ["transcript": Self.transcript, "title": "Budget call",
                                         "project": "alpha"])
        for poll in requests.dropFirst() {
            #expect(poll.httpMethod == "GET")
            #expect(poll.url?.path() == "/v1/recap/jobs/job-1")
            #expect(poll.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        }
    }

    @Test func aRecapOfASampledTranscriptSaysSo() async throws {
        let (gw, _, recapper) = make([
            Self.accepted,
            .json(200, #"{"status":"done","recap":" Short. \n","truncated":true}"#),
        ])
        let recap = try await recapper.recap(transcript: Self.transcript, config: gw.config)
        #expect(recap == "Short.\n\n" + MeetingRecapper.truncatedNote)
    }

    @Test func tooLittleSpeechAsksNothingOfTheGateway() async throws {
        let (gw, _, recapper) = make([Self.accepted, Self.done])
        await #expect(throws: RecapError.nothingToRecap) {
            _ = try await recapper.recap(transcript: "[00:00:01] You: Hello, can you hear me?",
                                         config: gw.config)
        }
        #expect(gw.requests.isEmpty)
    }

    // MARK: Failures

    @Test func aFailedJobThrowsAndIsCancelled() async throws {
        let (gw, _, recapper) = make([
            Self.accepted,
            .json(200, #"{"status":"failed","error":"model_error"}"#),
            Reply(status: 204),
        ])
        await #expect(throws: RecapError.jobFailed(reason: "model_error")) {
            _ = try await recapper.recap(transcript: Self.transcript, config: gw.config)
        }
        #expect(gw.requests.last?.httpMethod == "DELETE")
        #expect(gw.requests.last?.url?.path() == "/v1/recap/jobs/job-1")
    }

    @Test func aGatewayWithoutRecapsIsAnErrorAtOnce() async throws {
        let (gw, clock, recapper) = make([.json(404, #"{"error":"not_found"}"#)])
        await #expect(throws: GatewayError.http(status: 404)) {
            _ = try await recapper.recap(transcript: Self.transcript, config: gw.config)
        }
        #expect(gw.requests.count == 1)
        #expect(clock.sleeps.isEmpty)
    }

    @Test func aJobTheGatewayForgotIsNotCancelled() async throws {
        let (gw, _, recapper) = make([Self.accepted, .json(404, #"{"error":"not_found"}"#)])
        await #expect(throws: GatewayError.http(status: 404)) {
            _ = try await recapper.recap(transcript: Self.transcript, config: gw.config)
        }
        #expect(gw.requests.map(\.httpMethod) == ["POST", "GET"])
    }

    @Test func submitRetriesRateLimitsThenGivesUp() async throws {
        let (gw, clock, recapper) = make([
            .json(429, #"{"error":"rate_limited"}"#, headers: ["Retry-After": "30"]),
            .json(503, #"{"error":"upstream_unavailable"}"#),
            Self.accepted, Self.done,
        ])
        _ = try await recapper.recap(transcript: Self.transcript, config: gw.config)
        #expect(clock.sleeps == [30, 10, 10])

        let (down, _, second) = make([.json(429, #"{"error":"rate_limited"}"#)])
        await #expect(throws: GatewayError.rateLimited(retryAfter: nil)) {
            _ = try await second.recap(transcript: Self.transcript, config: down.config)
        }
        #expect(down.requests.count == 5)
    }

    @Test func pollingSurvivesTransientErrors() async throws {
        let (gw, _, recapper) = make([
            Self.accepted, .offline(), .json(502, #"{"error":"upstream_error"}"#), Self.done,
        ])
        #expect(try await recapper.recap(transcript: Self.transcript, config: gw.config) == Self.markdown)
    }

    @Test func aJobThatRunsTooLongTimesOutAndIsCancelled() async throws {
        let (gw, clock, recapper) = make([
            Self.accepted,
            .json(200, #"{"status":"running"}"#, headers: ["Retry-After": "60"]),
        ], timing: .init(runTimeout: 300))
        await #expect(throws: RecapError.timedOut) {
            _ = try await recapper.recap(transcript: Self.transcript, config: gw.config)
        }
        #expect(clock.sleeps.reduce(0, +) <= 10 + 300)
        #expect(gw.requests.last?.httpMethod == "DELETE")
    }

    @Test func aCancelledWaitCancelsTheJob() async throws {
        let (gw, clock, recapper) = make([
            Self.accepted, .json(200, #"{"status":"running"}"#, headers: ["Retry-After": "10"]),
        ])
        clock.cancelAtSleep = 2
        await #expect(throws: CancellationError.self) {
            _ = try await recapper.recap(transcript: Self.transcript, config: gw.config)
        }
        #expect(gw.requests.last?.httpMethod == "DELETE")
    }

    @Test func doneWithoutARecapIsNotAnAnswer() async throws {
        #expect(throws: GatewayError.badResponse) {
            try GatewayClient.decodeRecapJob(Data(#"{"status":"done","recap":"  "}"#.utf8))
        }
        #expect(throws: GatewayError.badResponse) {
            try GatewayClient.decodeRecapJob(Data(#"{"status":"done"}"#.utf8))
        }
        #expect(try GatewayClient.decodeRecapJob(Data(#"{"status":"queued","position":3}"#.utf8))
                == .queued(position: 3))
    }

    // MARK: Into the file

    private func finishedTranscript() throws -> MeetingTranscriptWriter {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-recap-tests-\(UUID().uuidString)")
        let w = try MeetingTranscriptWriter(folder: dir, date: Date(timeIntervalSince1970: 1_800_000_000),
                                            contextTitle: "Budget call", project: "alpha")
        for index in 0..<12 {
            try w.append(start: Double(index * 10), end: Double(index * 10 + 2),
                         label: index.isMultiple(of: 2) ? "You" : "Them",
                         text: "This is line number \(index).")
        }
        try w.finalize(duration: 125, modelLine: "parakeet (gateway)")
        return w
    }

    @Test @MainActor func aRecapLandsAtTheTopOfTheSavedTranscript() async throws {
        let (gw, _, recapper) = make([Self.accepted, Self.done])
        let w = try finishedTranscript()
        let before = try String(contentsOf: w.fileURL, encoding: .utf8)
        let written = try await w.addRecap(using: recapper, config: gw.config)
        #expect(written.written == [w.fileURL])
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(md == before.replacingOccurrences(
            of: "## Transcript", with: "## Recap\n\n\(Self.markdown)\n\n## Transcript"))
        let sent = try body(gw.requests[0])
        #expect(sent["title"] == "Budget call")
        #expect(sent["project"] == "alpha")
        #expect(sent["transcript"] == w.recapSource())
    }

    @Test @MainActor func aFailureLeavesTheFileUnchanged() async throws {
        let w = try finishedTranscript()
        let before = try Data(contentsOf: w.fileURL)
        let modified = try FileManager.default.attributesOfItem(atPath: w.fileURL.path)[.modificationDate] as? Date
        let failures: [[Reply]] = [
            [Self.accepted, .json(200, #"{"status":"failed","error":"timeout"}"#), Reply(status: 204)],
            [.json(404, #"{"error":"not_found"}"#)],
            [.json(401, #"{"error":"unauthorized"}"#)],
            [Self.accepted, .json(200, #"{"status":"done","recap":""}"#), Reply(status: 204)],
            [.offline()],
        ]
        for replies in failures {
            let (gw, _, recapper) = make(replies)
            await #expect(throws: (any Error).self) {
                _ = try await w.addRecap(using: recapper, config: gw.config)
            }
        }
        #expect(try Data(contentsOf: w.fileURL) == before)
        #expect(try FileManager.default.attributesOfItem(atPath: w.fileURL.path)[.modificationDate] as? Date == modified)
        #expect(try FileManager.default.contentsOfDirectory(atPath: w.folderURL.path) == ["transcript.md"])
        #expect(w.recap == nil)
    }
}
