//
//  MeetingTranscriber.swift
//  muesli
//
//  Turns closed speech chunks into transcript lines through the gateway.
//  MeetingSession calls `transcribe` for one chunk at a time, in order. A
//  chunk the gateway cannot take (after the client's own retries) is never
//  dropped: it becomes a "transcription failed" marker in the transcript and
//  is remembered, and `retryFailed` re-cuts it from the meeting WAV at
//  finalize. Only disk errors are thrown; gateway errors end up as markers.
//

import Foundation
import os

nonisolated enum MeetingChannel: Sendable, Equatable {
    case mic, system

    /// Transcript label before any diarization: who this channel is.
    var label: String { self == .mic ? "You" : "Them" }
    /// Channel index in the meeting WAV (L = mic, R = system).
    var wavChannel: Int { self == .mic ? 0 : 1 }
}

/// A chunk that still has no transcript, by position on the meeting clock.
nonisolated struct FailedChunk: Sendable, Equatable {
    var startSample: Int
    var sampleCount: Int
    var channel: MeetingChannel

    var start: Double { Double(startSample) / MicRecorder.sampleRate }
    var end: Double { Double(startSample + sampleCount) / MicRecorder.sampleRate }
}

@MainActor
final class MeetingTranscriber {
    typealias SpeakerSpans = @MainActor () async -> (spans: [SpeakerSpan], available: Bool)

    private let log = Logger(subsystem: "studio.oio.muesli", category: "Transcriber")
    private let client: GatewayClient
    private let config: () -> GatewayConfig?
    private let vocabRules: () -> [VocabRule]
    private let speakerSpans: SpeakerSpans
    private let now: () -> Date
    private let livePolicy: GatewayRetryPolicy
    private let finalizePolicy: GatewayRetryPolicy

    private var transcript: MeetingTranscriptWriter?
    private(set) var circuit = GatewayCircuit()
    private(set) var failed: [FailedChunk] = []
    /// `model` from the last 200, for the transcript's model line.
    private(set) var lastModel: String?
    private(set) var lastCommittedLine = ""
    private(set) var remoteSpeakersSeen: Set<Int> = []
    private var lastRemoteSpeaker: Int?
    /// Called once per 401 so Settings and the HUD can say so.
    var onUnauthorized: (() -> Void)?

    init(client: GatewayClient,
         config: @escaping () -> GatewayConfig?,
         vocabRules: @escaping () -> [VocabRule],
         speakerSpans: @escaping SpeakerSpans,
         now: @escaping () -> Date = Date.init,
         livePolicy: GatewayRetryPolicy = .live,
         finalizePolicy: GatewayRetryPolicy = GatewayRetryPolicy(maxAttempts: 3, maxRetryAfter: 20)) {
        self.client = client
        self.config = config
        self.vocabRules = vocabRules
        self.speakerSpans = speakerSpans
        self.now = now
        self.livePolicy = livePolicy
        self.finalizePolicy = finalizePolicy
    }

    /// Start a meeting: fresh state, lines go to `transcript`.
    func begin(transcript: MeetingTranscriptWriter) {
        self.transcript = transcript
        circuit = GatewayCircuit()
        failed = []
        lastModel = nil
        lastCommittedLine = ""
        remoteSpeakersSeen = []
        lastRemoteSpeaker = nil
    }

    func end() { transcript = nil }

    /// The user changed the URL or key, or a connection test passed.
    func gatewaySettingsChanged() { circuit.reset() }

    /// Transcribe one chunk and append its lines, or mark it failed.
    func transcribe(chunk: SpeechChunk, channel: MeetingChannel) async throws {
        let pending = FailedChunk(startSample: chunk.startSample,
                                  sampleCount: chunk.samples.count, channel: channel)
        let decision = circuit.decision(now: now())
        guard decision != .skip else {
            try markFailed(pending)
            return
        }
        switch await send(chunk.samples, policy: decision == .probe ? .single : livePolicy) {
        case .success(let sentences):
            try await commit(sentences, offset: pending.start, channel: channel)
        case .failure(let error):
            log.error("Chunk at \(pending.start, privacy: .public)s failed: \(error.userMessage, privacy: .public)")
            try markFailed(pending)
        }
    }

    /// Finalize: give every failed chunk one more go, re-cut from the
    /// meeting audio by `read`. Stops early once the gateway shows it is
    /// still down or still rejects the key. Returns how many remain failed.
    @discardableResult
    func retryFailed(read: (FailedChunk) throws -> [Float]) async throws -> Int {
        guard !failed.isEmpty else { return 0 }
        // A cool-down from minutes ago says nothing about now; a 401 still
        // stands unless the user fixed the key (which resets the circuit).
        if !circuit.unauthorized { circuit.reset() }
        for chunk in failed.sorted(by: { $0.startSample < $1.startSample }) {
            guard !circuit.isOpen else { break }
            let samples: [Float]
            do {
                samples = try read(chunk)
            } catch {
                log.error("Could not re-read audio for the chunk at \(chunk.start, privacy: .public)s: \(error.localizedDescription, privacy: .public)")
                continue
            }
            guard !samples.isEmpty else { continue }
            switch await send(samples, policy: finalizePolicy) {
            case .success(let sentences):
                failed.removeAll { $0 == chunk }
                transcript?.removeFailure(start: chunk.start, label: chunk.channel.label)
                try await commit(sentences, offset: chunk.start, channel: chunk.channel)
            case .failure(let error):
                log.error("Retry of the chunk at \(chunk.start, privacy: .public)s failed: \(error.userMessage, privacy: .public)")
            }
        }
        return failed.count
    }

    // MARK: - Internals

    private func send(_ samples: [Float],
                      policy: GatewayRetryPolicy) async -> Result<[AlignedSentence], GatewayError> {
        let failure: GatewayError
        if let config = config() {
            do {
                let result = try await client.transcribe(
                    wav: WAVEncoder.mono16(samples), config: config, policy: policy)
                circuit.recordSuccess()
                lastModel = result.model ?? lastModel
                return .success(result.sentences)
            } catch let error as GatewayError {
                failure = error
            } catch {
                failure = .transport(error.localizedDescription)
            }
        } else {
            failure = .notConfigured
        }
        let wasUnauthorized = circuit.unauthorized
        circuit.recordFailure(failure, now: now())
        if circuit.unauthorized, !wasUnauthorized { onUnauthorized?() }
        return .failure(failure)
    }

    private func markFailed(_ chunk: FailedChunk) throws {
        failed.append(chunk)
        try transcript?.appendFailure(start: chunk.start, end: chunk.end,
                                      label: chunk.channel.label)
    }

    /// Sentence times arrive relative to the chunk; `offset` (the chunk's
    /// start on the meeting clock) puts them on the meeting timeline.
    private func commit(_ sentences: [AlignedSentence], offset: Double,
                        channel: MeetingChannel) async throws {
        guard !sentences.isEmpty else { return }
        let (spans, diarizationAvailable) = await speakerSpans()
        let rules = vocabRules()
        for sentence in sentences {
            let text = TranscriptPostProcessor
                .applyingVocabulary(sentence.text, rules: rules)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let start = offset + sentence.start
            let end = offset + sentence.end
            guard !TranscriptPostProcessor.isLikelyHallucination(text, duration: end - start) else {
                log.info("Dropped a likely hallucination (\(text.count, privacy: .public) chars)")
                continue
            }
            var pieces: [(start: Double, end: Double, label: String, text: String)] = []
            switch channel {
            case .mic:
                pieces = [(start, end, "You", text)]
            case .system:
                guard diarizationAvailable else {
                    lastRemoteSpeaker = nil
                    pieces = [(start, end, "Them", text)]
                    break
                }
                // Word-level attribution: a run-on "sentence" spanning a
                // speaker handoff (question + answer) is split at the
                // diarization boundary instead of landing on one speaker.
                for segment in SpeakerMapper.attribute(
                    text: text, start: start, end: end,
                    in: spans, previous: lastRemoteSpeaker
                ) {
                    lastRemoteSpeaker = segment.speaker ?? lastRemoteSpeaker
                    let label: String
                    if let speaker = segment.speaker {
                        remoteSpeakersSeen.insert(speaker)
                        label = "Speaker \(speaker + 1)"
                    } else {
                        label = "Them"
                    }
                    pieces.append((segment.start, segment.end, label, segment.text))
                }
            }
            for piece in pieces {
                try transcript?.append(start: piece.start, end: piece.end,
                                       label: piece.label, text: piece.text)
                lastCommittedLine = "\(piece.label): \(piece.text)"
            }
        }
    }
}
