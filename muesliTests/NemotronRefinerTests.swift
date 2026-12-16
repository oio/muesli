//
//  NemotronRefinerTests.swift
//  muesliTests
//
//  The refine-jobs client against a fake gateway: docs/gateway-api.md,
//  "v1.1: refine jobs". Waits run on a fake clock.
//

import Foundation
import Testing
@testable import muesli

/// A clock whose `sleep` returns at once and moves `now` forward.
nonisolated final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    private var recorded: [TimeInterval] = []
    var now: Date { lock.withLock { current } }
    var sleeps: [TimeInterval] { lock.withLock { recorded } }
    /// The sleep with this index (0-based) throws CancellationError
    /// instead: the task was cancelled while waiting.
    var cancelAtSleep: Int?
    func sleep(_ seconds: TimeInterval) throws {
        try lock.withLock {
            if recorded.count == cancelAtSleep { throw CancellationError() }
            recorded.append(seconds)
            current = current.addingTimeInterval(seconds)
        }
    }
}

nonisolated final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RefineProgress] = []
    var all: [RefineProgress] { lock.withLock { recorded } }
    func add(_ progress: RefineProgress) { lock.withLock { recorded.append(progress) } }
}

struct NemotronRefinerTests {
    private typealias Reply = StubURLProtocol.Reply

    private static let accepted = Reply.json(202, #"{"job":"job-1","status":"queued"}"#,
                                             headers: ["Retry-After": "20"])
    private static let done = Reply.json(200, """
        {"status":"done","model":"nemotron-3.5-transcribe-30b-a4b-nvfp4","text":"Hello there",
         "words":[{"start":0.48,"end":0.71,"text":"Hello","speaker":"0"},
                  {"start":0.9,"end":1.2,"text":" there ","speaker":"1"}],
         "skipped":[{"start":600.0,"end":900.0,"reason":"loop"}]}
        """)

    private func make(_ replies: [StubURLProtocol.Reply],
                      timing: NemotronRefiner.Timing = .init())
        -> (gw: FakeGateway, clock: FakeClock, refiner: NemotronRefiner) {
        let gw = FakeGateway(replies)
        let clock = FakeClock()
        let refiner = NemotronRefiner(client: gw.client, timing: timing,
                                      now: { clock.now }, sleep: { try clock.sleep($0) })
        return (gw, clock, refiner)
    }

    /// `seconds` of audible audio on both channels.
    private func audio(seconds: Double) -> [Float] {
        [Float](repeating: 0.1, count: Int(seconds * 16_000))
    }

    // MARK: 202 → poll → done

    @Test func uploadsPollsHonouringRetryAfterAndMapsTheWords() async throws {
        let (gw, clock, refiner) = make([
            Self.accepted,
            .json(200, #"{"status":"queued","position":2}"#, headers: ["Retry-After": "30"]),
            .json(200, #"{"status":"running"}"#, headers: ["Retry-After": "10"]),
            Self.done,
        ])
        let progress = ProgressLog()
        let out = try await refiner.transcribe(mic: audio(seconds: 2), system: audio(seconds: 2),
                                               language: "it", config: gw.config) { progress.add($0) }

        #expect(out.words == [
            RefinedWord(start: 0.48, end: 0.71, text: "Hello", localSpeaker: "0/0"),
            RefinedWord(start: 0.9, end: 1.2, text: "there", localSpeaker: "0/1"),
        ])
        #expect(out.model == "nemotron-3.5-transcribe-30b-a4b-nvfp4")
        #expect(out.notes == ["00:10:00–00:15:00: left out (loop)"])
        // Retry-After of the 202, then of each poll answer.
        #expect(clock.sleeps == [20, 30, 10])

        let requests = gw.requests
        #expect(requests.count == 4)
        #expect(requests[0].httpMethod == "POST")
        #expect(requests[0].url?.path() == "/v1/refine/jobs")
        #expect(requests[0].url?.query() == "language=it")
        #expect(requests[0].value(forHTTPHeaderField: "Content-Type") == "audio/wav")
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        for poll in requests.dropFirst() {
            #expect(poll.httpMethod == "GET")
            #expect(poll.url?.path() == "/v1/refine/jobs/job-1")
            #expect(poll.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        }
        #expect(progress.all == [
            RefineProgress(window: 1, total: 1, phase: .uploading),
            RefineProgress(window: 1, total: 1, phase: .queued(position: nil)),
            RefineProgress(window: 1, total: 1, phase: .queued(position: 2)),
            RefineProgress(window: 1, total: 1, phase: .running),
        ])
    }

    @Test func pollsEveryFewSecondsWithoutRetryAfterAndClampsABadOne() async throws {
        let (gw, clock, refiner) = make([
            .json(202, #"{"job":"j","status":"queued"}"#),
            .json(200, #"{"status":"running"}"#, headers: ["Retry-After": "86400"]),
            .json(200, #"{"status":"running"}"#, headers: ["Retry-After": "0"]),
            Self.done,
        ])
        _ = try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        #expect(clock.sleeps == [5, 60, 1])
    }

    @Test func windowsAreSentOneAtATimeAndTimesMoveToTheMeetingClock() async throws {
        // 20 min + 1 s of audio: two windows, the second starting at 1,200 s.
        let (gw, _, refiner) = make([
            .json(202, #"{"job":"a","status":"queued"}"#, headers: ["Retry-After": "1"]),
            .json(200, #"{"status":"done","model":"m","text":"one","words":[{"start":1,"end":2,"text":"one","speaker":"0"}]}"#),
            .json(202, #"{"job":"b","status":"queued"}"#, headers: ["Retry-After": "1"]),
            .json(200, #"{"status":"done","model":"m","text":"two","words":[{"start":0.5,"end":0.8,"text":"two","speaker":0}]}"#),
        ])
        let samples = audio(seconds: 1_201)
        let progress = ProgressLog()
        let out = try await refiner.transcribe(mic: samples, system: samples, config: gw.config) {
            progress.add($0)
        }
        #expect(out.words == [
            RefinedWord(start: 1, end: 2, text: "one", localSpeaker: "0/0"),
            // Same speaker id, other window: a different local speaker.
            RefinedWord(start: 1_200.5, end: 1_200.8, text: "two", localSpeaker: "1200/0"),
        ])
        // The second upload only happens after the first job was fetched.
        #expect(gw.requests.map { "\($0.httpMethod ?? "") \($0.url?.path() ?? "")" } == [
            "POST /v1/refine/jobs", "GET /v1/refine/jobs/a",
            "POST /v1/refine/jobs", "GET /v1/refine/jobs/b",
        ])
        #expect(progress.all.first == RefineProgress(window: 1, total: 2, phase: .uploading))
        #expect(progress.all.last?.window == 2)
    }

    @Test func aSilentRecordingIsNotUploaded() async throws {
        let (gw, _, refiner) = make([Self.accepted, Self.done])
        let silence = [Float](repeating: 0, count: 32_000)
        let out = try await refiner.transcribe(mic: silence, system: silence, config: gw.config)
        #expect(out.words.isEmpty)
        #expect(gw.requests.isEmpty)
    }

    @Test func silenceFromTheServerIsNoWords() async throws {
        let (gw, _, refiner) = make([
            Self.accepted, .json(200, #"{"status":"done","model":"m","text":"","words":[]}"#),
        ])
        let out = try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                               config: gw.config)
        #expect(out.words.isEmpty)
    }

    // MARK: failures keep Parakeet (they throw)

    @Test func notFoundOnPollThrowsAtOnce() async throws {
        // A restart of the gateway or of the transcription server lost the job.
        let (gw, _, refiner) = make([Self.accepted, .json(404, #"{"error":"not_found"}"#)])
        await #expect(throws: GatewayError.http(status: 404)) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
        #expect(gw.requests.count == 2)
    }

    @Test func failedJobThrowsItsReason() async throws {
        let (gw, _, refiner) = make([
            Self.accepted, .json(200, #"{"status":"failed","error":"model_error"}"#),
        ])
        await #expect(throws: RefineError.jobFailed(reason: "model_error")) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
    }

    @Test func aWindowThatNeverFinishesTimesOutThirtyMinutesAfterItStartedRunning() async throws {
        let (gw, clock, refiner) = make([
            Self.accepted,
            .json(200, #"{"status":"running"}"#, headers: ["Retry-After": "60"]),
        ])
        let started = clock.now
        await #expect(throws: RefineError.timedOut) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
        // 20 s until the first poll (which says running), then 30 minutes.
        #expect(clock.now.timeIntervalSince(started) == 20 + 1_800)
        // Giving up cancels the job.
        let last = try #require(gw.requests.last)
        #expect(last.httpMethod == "DELETE")
        #expect(last.url?.path() == "/v1/refine/jobs/job-1")
        #expect(last.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        #expect(gw.requests.count { $0.httpMethod == "DELETE" } == 1)
    }

    @Test func timeInTheQueueIsNotCounted() async throws {
        // 45 minutes queued, then running, then done.
        let queued = Reply.json(200, #"{"status":"queued","position":3}"#, headers: ["Retry-After": "60"])
        let (gw, clock, refiner) = make(
            [Self.accepted] + Array(repeating: queued, count: 45)
            + [.json(200, #"{"status":"running"}"#, headers: ["Retry-After": "60"]), Self.done])
        let started = clock.now
        let out = try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                               config: gw.config)
        #expect(out.words.count == 2)
        #expect(clock.now.timeIntervalSince(started) > 2_700)
        #expect(!gw.requests.contains { $0.httpMethod == "DELETE" })
    }

    @Test func aJobStuckInTheQueueIsGivenUpAndCancelled() async throws {
        let (gw, clock, refiner) = make([
            Self.accepted,
            .json(200, #"{"status":"queued","position":1}"#, headers: ["Retry-After": "60"]),
        ])
        let started = clock.now
        await #expect(throws: RefineError.timedOut) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
        let waited = clock.now.timeIntervalSince(started)
        #expect(waited <= 10_800 && waited > 10_700)
        #expect(gw.requests.last?.httpMethod == "DELETE")
    }

    @Test func aGatewayThatStopsAnsweringIsGivenUpAfterThirtyMinutes() async throws {
        let (gw, clock, refiner) = make([Self.accepted, .offline()])
        let started = clock.now
        await #expect(throws: RefineError.timedOut) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
        let waited = clock.now.timeIntervalSince(started)
        #expect(waited <= 1_800 && waited > 1_700)
        #expect(gw.requests.last?.httpMethod == "DELETE")
    }

    // MARK: giving up cancels the job (DELETE)

    @Test func aFailedJobAndAnUnusableAnswerAreCancelled() async throws {
        for reply in [Reply.json(200, #"{"status":"failed","error":"timeout"}"#),
                      Reply.json(200, #"{"status":"exploded"}"#),
                      Reply.json(401, #"{"error":"unauthorized"}"#)] {
            let (gw, _, refiner) = make([Self.accepted, reply])
            _ = try? await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                              config: gw.config)
            #expect(gw.requests.map(\.httpMethod) == ["POST", "GET", "DELETE"])
        }
    }

    @Test func aLostJobIsNotCancelled() async throws {
        let (gw, _, refiner) = make([Self.accepted, .json(404, #"{"error":"not_found"}"#)])
        _ = try? await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                          config: gw.config)
        #expect(gw.requests.map(\.httpMethod) == ["POST", "GET"])
    }

    @Test func cancellationWhileWaitingCancelsTheJobAndAFailingDeleteIsIgnored() async throws {
        // Quit during the refinement: the wait is cancelled after one poll.
        // The DELETE itself gets a 503 here; the error thrown is still the
        // cancellation.
        let (gw, clock, refiner) = make([
            Self.accepted,
            .json(200, #"{"status":"running"}"#, headers: ["Retry-After": "10"]),
            .json(503, #"{"error":"upstream_unavailable"}"#),
        ])
        clock.cancelAtSleep = 1
        await #expect(throws: CancellationError.self) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
        #expect(gw.requests.map(\.httpMethod) == ["POST", "GET", "DELETE"])
    }

    @Test func aFinishedJobIsNotCancelled() async throws {
        let (gw, _, refiner) = make([Self.accepted, Self.done])
        _ = try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        #expect(gw.requests.map(\.httpMethod) == ["POST", "GET"])
    }

    @Test func cancelRequestOnTheWire() async throws {
        let gw = FakeGateway([StubURLProtocol.Reply(status: 204)])
        try await gw.client.cancelRefineJob(id: "job-9", config: gw.config)
        let request = try #require(gw.requests.first)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.path() == "/v1/refine/jobs/job-9")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
    }

    @Test func unauthorizedUploadThrowsWithoutRetry() async throws {
        let (gw, clock, refiner) = make([.json(401, #"{"error":"unauthorized"}"#)])
        await #expect(throws: GatewayError.unauthorized) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
        #expect(gw.requests.count == 1)
        #expect(clock.sleeps.isEmpty)
    }

    @Test func tooLongUploadThrowsWithoutRetry() async throws {
        let (gw, _, refiner) = make([.json(413, #"{"error":"too_long"}"#)])
        await #expect(throws: GatewayError.tooLarge(reason: "too_long")) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
        #expect(gw.requests.count == 1)
    }

    @Test func aLoopThatGotThroughIsAFailure() async throws {
        let looped = Array(repeating: "to", count: 60).joined(separator: " ")
        let (gw, _, refiner) = make([
            Self.accepted,
            .json(200, #"{"status":"done","model":"m","text":"\#(looped)","words":[{"start":0,"end":1,"text":"to","speaker":"0"}]}"#),
        ])
        await #expect(throws: RefineError.jobFailed(reason: "looped")) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
    }

    @Test func aBodyThatIsNotTheContractIsABadResponse() async throws {
        let (gw, _, refiner) = make([Self.accepted, .json(200, #"{"status":"exploded"}"#)])
        await #expect(throws: GatewayError.badResponse) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
    }

    // MARK: 429 / 503 retry

    @Test func rateLimitedAndUnavailableUploadsAreRetriedHonouringRetryAfter() async throws {
        let (gw, clock, refiner) = make([
            .json(429, #"{"error":"rate_limited"}"#, headers: ["Retry-After": "45"]),
            .json(503, #"{"error":"upstream_unavailable"}"#),
            Self.accepted,
            Self.done,
        ])
        let out = try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                               config: gw.config)
        #expect(out.words.count == 2)
        // Retry-After, then the policy's own backoff for the second retry, then the poll wait.
        #expect(clock.sleeps == [45, 10, 20])
        #expect(gw.requests.map(\.httpMethod) == ["POST", "POST", "POST", "GET"])
    }

    @Test func anUploadThatKeepsFailingGivesUp() async throws {
        let (gw, clock, refiner) = make([.json(503, #"{"error":"upstream_unavailable"}"#,
                                               headers: ["Retry-After": "600"])])
        await #expect(throws: GatewayError.upstream(status: 503, retryAfter: 600)) {
            try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                         config: gw.config)
        }
        #expect(gw.requests.count == 5)
        // A long Retry-After is capped, so a refinement cannot hang on it.
        #expect(clock.sleeps == [120, 120, 120, 120])
    }

    @Test func transientPollErrorsAreRetriedUntilTheJobIsDone() async throws {
        let (gw, clock, refiner) = make([
            Self.accepted,
            .offline(),
            .json(503, #"{"error":"upstream_unavailable"}"#, headers: ["Retry-After": "7"]),
            .json(429, #"{"error":"rate_limited"}"#),
            Self.done,
        ])
        let out = try await refiner.transcribe(mic: audio(seconds: 1), system: audio(seconds: 1),
                                               config: gw.config)
        #expect(out.words.count == 2)
        #expect(clock.sleeps == [20, 5, 7, 20])
        #expect(gw.requests.count == 5)
    }

    // MARK: wire

    @Test func jobIdIsOnePathComponent() async throws {
        let gw = FakeGateway([.json(200, #"{"status":"running"}"#)])
        let status = try await gw.client.refineJob(id: "a/b c", config: gw.config)
        #expect(status == RefineJobStatus(state: .running, retryAfter: nil))
        #expect(gw.requests.first?.url?.absoluteString.hasSuffix("/v1/refine/jobs/a%2Fb%20c") == true)
    }

    @Test func a202WithoutAJobIdIsABadResponse() async throws {
        let gw = FakeGateway([.json(202, #"{"status":"queued"}"#)])
        await #expect(throws: GatewayError.badResponse) {
            try await gw.client.createRefineJob(wav: FakeGateway.wav, config: gw.config)
        }
    }

    @Test func progressTextForTheHUD() {
        #expect(RefineProgress(window: 2, total: 3, phase: .uploading).hudText
                == "refining transcript 2/3 · uploading…")
        #expect(RefineProgress(window: 2, total: 3, phase: .queued(position: 2)).hudText
                == "refining transcript 2/3 · queued (2)…")
        #expect(RefineProgress(window: 2, total: 3, phase: .queued(position: nil)).hudText
                == "refining transcript 2/3 · queued…")
        #expect(RefineProgress(window: 2, total: 3, phase: .running).hudText
                == "refining transcript 2/3…")
    }
}
