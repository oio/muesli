//
//  MeetingTranscriberTests.swift
//  muesliTests
//
//  What happens to a meeting chunk between the chunker and the transcript:
//  timeline mapping, failure markers, the 401 halt and the retry at finalize.
//

import Foundation
import Testing
@testable import muesli

struct MeetingTranscriberTests {
    final class Clock {
        var now = Date(timeIntervalSince1970: 2_000_000)
    }

    private func makeWriter() throws -> MeetingTranscriptWriter {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-transcriber-tests-\(UUID().uuidString)")
        return try MeetingTranscriptWriter(folder: dir, date: Date(timeIntervalSince1970: 1_780_000_000))
    }

    private func makeTranscriber(_ gw: FakeGateway, clock: Clock = Clock(),
                                 config: (() -> GatewayConfig?)? = nil,
                                 rules: [VocabRule] = []) -> MeetingTranscriber {
        MeetingTranscriber(client: gw.client,
                           config: config ?? { gw.config },
                           vocabRules: { rules },
                           speakerSpans: { ([], false) },
                           now: { clock.now })
    }

    /// 2 s of audio starting `seconds` into the meeting.
    private func chunk(at seconds: Int) -> SpeechChunk {
        SpeechChunk(samples: [Float](repeating: 0.1, count: 32_000), startSample: seconds * 16_000)
    }

    private func read(_ writer: MeetingTranscriptWriter) throws -> String {
        try String(contentsOf: writer.fileURL, encoding: .utf8)
    }

    @Test func sentenceTimesLandOnTheMeetingTimeline() async throws {
        let gw = FakeGateway([.json(200, FakeGateway.okBody)])
        let writer = try makeWriter()
        let transcriber = makeTranscriber(gw)
        transcriber.begin(transcript: writer)

        // Chunk starts 10 min 5 s in; sentences are at 0.48 s and 3.2 s of it.
        try await transcriber.transcribe(chunk: chunk(at: 605), channel: .mic)

        #expect(writer.segments == [
            .init(start: 605.48, end: 607.91, label: "You", text: "First sentence."),
            .init(start: 608.2, end: 610.75, label: "You", text: "Second one."),
        ])
        #expect(try read(writer).contains("[00:10:05] You: First sentence. Second one."))
        #expect(transcriber.lastCommittedLine == "You: Second one.")
        #expect(transcriber.lastModel == "parakeet-tdt-0.6b-v3")
        #expect(transcriber.failed.isEmpty)
    }

    @Test func systemChannelWithoutDiarizationIsThemAndVocabularyApplies() async throws {
        let gw = FakeGateway([.json(200, #"{"text":"x","sentences":[{"text":"Ask clod about it.","start":1.0,"end":3.0}],"duration":4,"model":"m"}"#)])
        let writer = try makeWriter()
        let transcriber = makeTranscriber(gw, rules: [VocabRule(phrase: "clod", replacement: "Claude")])
        transcriber.begin(transcript: writer)
        try await transcriber.transcribe(chunk: chunk(at: 0), channel: .system)
        #expect(writer.segments == [.init(start: 1, end: 3, label: "Them", text: "Ask Claude about it.")])
    }

    @Test func aChunkThatStillFailsIsMarkedThenRecoveredAtFinalize() async throws {
        let gw = FakeGateway([.json(503, #"{"error":"upstream_unavailable"}"#)])
        let writer = try makeWriter()
        let transcriber = makeTranscriber(gw)
        transcriber.begin(transcript: writer)

        try await transcriber.transcribe(chunk: chunk(at: 65), channel: .system)

        // All five attempts used, then marked: on disk at once, and remembered.
        #expect(gw.requests.count == 5)
        #expect(gw.sleeps.delays == [1, 2, 4, 8])
        #expect(transcriber.failed == [FailedChunk(startSample: 65 * 16_000, sampleCount: 32_000, channel: .system)])
        #expect(try read(writer).contains("[00:01:05] … transcription failed (Them, 2 s) …"))
        #expect(transcriber.circuit.isOpen)

        // The gateway is back by the end of the meeting.
        gw.script([.json(200, FakeGateway.okBody)])
        var asked: [FailedChunk] = []
        let remaining = try await transcriber.retryFailed { failed in
            asked.append(failed)
            return [Float](repeating: 0.1, count: failed.sampleCount)
        }

        #expect(remaining == 0)
        #expect(asked == [FailedChunk(startSample: 65 * 16_000, sampleCount: 32_000, channel: .system)])
        #expect(writer.failureCount == 0)
        #expect(writer.segments.first == .init(start: 65.48, end: 67.91, label: "Them", text: "First sentence."))
        try writer.finalize(duration: 120, modelLine: "m")
        let final = try read(writer)
        #expect(!final.contains("transcription failed"))
        #expect(final.contains("[00:01:05] Them: First sentence. Second one."))
    }

    @Test func aChunkThatNeverRecoversStaysMarkedInTheFinalTranscript() async throws {
        let gw = FakeGateway([.json(503, "{}")])
        let writer = try makeWriter()
        let transcriber = makeTranscriber(gw)
        transcriber.begin(transcript: writer)
        try await transcriber.transcribe(chunk: chunk(at: 5), channel: .mic)

        let remaining = try await transcriber.retryFailed { _ in [0.1, 0.1] }
        #expect(remaining == 1)
        try writer.finalize(duration: 60, modelLine: "m")
        #expect(try read(writer).contains("[00:00:05] … transcription failed (You, 2 s) …"))
    }

    @Test func whileTheGatewayIsDownChunksAreMarkedWithoutPilingUpRequests() async throws {
        let gw = FakeGateway([.json(503, "{}")])
        let clock = Clock()
        let writer = try makeWriter()
        let transcriber = makeTranscriber(gw, clock: clock)
        transcriber.begin(transcript: writer)

        try await transcriber.transcribe(chunk: chunk(at: 0), channel: .mic)      // 5 tries
        clock.now += 10
        try await transcriber.transcribe(chunk: chunk(at: 10), channel: .mic)     // cooling: not sent
        #expect(gw.requests.count == 5)
        clock.now += 30
        try await transcriber.transcribe(chunk: chunk(at: 40), channel: .mic)     // probe: one try
        #expect(gw.requests.count == 6)
        #expect(transcriber.failed.count == 3)
        #expect(writer.failureCount == 3)

        // Back up: the next probe succeeds and normal service resumes.
        gw.script([.json(200, FakeGateway.okBody)])
        clock.now += 31
        try await transcriber.transcribe(chunk: chunk(at: 71), channel: .mic)
        #expect(!transcriber.circuit.isOpen)
        #expect(transcriber.failed.count == 3)
        #expect(try await transcriber.retryFailed { _ in [0.1, 0.1] } == 0)
    }

    @Test func unauthorizedHaltsSendingUntilTheKeyChanges() async throws {
        let gw = FakeGateway([.json(401, #"{"error":"unauthorized"}"#)])
        let writer = try makeWriter()
        let transcriber = makeTranscriber(gw)
        var notified = 0
        transcriber.onUnauthorized = { notified += 1 }
        transcriber.begin(transcript: writer)

        try await transcriber.transcribe(chunk: chunk(at: 0), channel: .mic)
        try await transcriber.transcribe(chunk: chunk(at: 10), channel: .mic)
        #expect(gw.requests.count == 1)           // halted after the first 401
        #expect(notified == 1)
        #expect(transcriber.circuit.unauthorized)
        #expect(transcriber.failed.count == 2)

        // Finalize with the key still wrong: nothing is sent, both stay marked.
        #expect(try await transcriber.retryFailed { _ in [0.1] } == 2)
        #expect(gw.requests.count == 1)

        // The user fixes the key in Settings.
        gw.script([.json(200, FakeGateway.okBody)])
        transcriber.gatewaySettingsChanged()
        try await transcriber.transcribe(chunk: chunk(at: 20), channel: .mic)
        #expect(gw.requests.count == 2)
        #expect(try await transcriber.retryFailed { _ in [0.1] } == 0)
        #expect(writer.failureCount == 0)
    }

    @Test func noGatewayConfiguredMarksTheChunkAndSendsNothing() async throws {
        let gw = FakeGateway([.json(200, FakeGateway.okBody)])
        let writer = try makeWriter()
        let transcriber = makeTranscriber(gw, config: { nil })
        transcriber.begin(transcript: writer)
        try await transcriber.transcribe(chunk: chunk(at: 3), channel: .mic)
        #expect(gw.requests.isEmpty)
        #expect(transcriber.failed.count == 1)
        #expect(writer.failureCount == 1)
    }

    @Test func aRejectedChunkIsMarkedButDoesNotStopTheNextOne() async throws {
        let gw = FakeGateway([.json(413, #"{"error":"too_long"}"#), .json(200, FakeGateway.okBody)])
        let writer = try makeWriter()
        let transcriber = makeTranscriber(gw)
        transcriber.begin(transcript: writer)
        try await transcriber.transcribe(chunk: chunk(at: 0), channel: .mic)
        try await transcriber.transcribe(chunk: chunk(at: 10), channel: .mic)
        #expect(gw.requests.count == 2)
        #expect(transcriber.failed.count == 1)
        #expect(writer.segments.contains { $0.text == "First sentence." })
    }

    @Test func retryStopsAtTheFirstSignThatTheGatewayIsStillDown() async throws {
        let gw = FakeGateway([.json(503, "{}")])
        let clock = Clock()
        let writer = try makeWriter()
        let transcriber = makeTranscriber(gw, clock: clock)
        transcriber.begin(transcript: writer)
        try await transcriber.transcribe(chunk: chunk(at: 0), channel: .mic)      // 5 tries
        try await transcriber.transcribe(chunk: chunk(at: 10), channel: .mic)     // skipped
        try await transcriber.transcribe(chunk: chunk(at: 20), channel: .mic)     // skipped
        #expect(gw.requests.count == 5)

        var reads = 0
        let remaining = try await transcriber.retryFailed { _ in reads += 1; return [0.1] }
        #expect(remaining == 3)
        #expect(reads == 1)                       // first retry failed: don't hammer for the rest
        #expect(gw.requests.count == 5 + 3)       // finalize policy: 3 tries
    }
}
