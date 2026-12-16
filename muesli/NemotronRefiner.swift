//
//  NemotronRefiner.swift
//  muesli
//
//  After a meeting, the recording is re-transcribed with NVIDIA Nemotron 3.5
//  Transcribe (30B-A4B, NVFP4) and replaces the live Parakeet transcript, as
//  in ora (commit 941a6a2). In muesli the model does not run on the Mac and
//  is never downloaded: it runs on the transcription server, behind the gateway's refine jobs
//  (docs/gateway-api.md, "v1.1: refine jobs"). This is the client side of
//  that contract:
//
//  - the L+R mixdown is cut into 20-minute windows, sent one at a time;
//  - each window is a job: upload (202), then poll, waiting the gateway's
//    Retry-After between polls, until it is done or failed;
//  - a window that has not finished 30 minutes after the first poll that
//    reported it running is a timeout (time in the queue is not counted);
//  - a job the app gives up on is cancelled (DELETE), so it frees the key's
//    job slot at once;
//  - any failure throws, and the caller keeps the Parakeet transcript.
//    Partial results are never mixed with Parakeet.
//
//  The server handles Nemotron's loops (re-running a window in 5-minute
//  pieces) and reports what it left out in `skipped`. Labelling the words is
//  the app's job (`TranscriptRefinement`), since only the app has the two
//  channels and the speaker spans.
//

import Foundation
import os

nonisolated enum RefineError: Error, Equatable, Sendable {
    /// The job ended as `failed` (`model_error`, `timeout`, `upstream_unavailable`).
    case jobFailed(reason: String)
    /// No finished window within the time limit.
    case timedOut
}

/// Where a refinement is, for the HUD.
nonisolated struct RefineProgress: Sendable, Equatable {
    enum Phase: Sendable, Equatable {
        case uploading
        case queued(position: Int?)
        case running
    }

    /// 1-based.
    var window: Int
    var total: Int
    var phase: Phase

    var hudText: String {
        let base = "refining transcript \(window)/\(total)"
        switch phase {
        case .uploading: return "\(base) · uploading…"
        case .queued(let position):
            if let position, position > 0 { return "\(base) · queued (\(position))…" }
            return "\(base) · queued…"
        case .running: return "\(base)…"
        }
    }
}

nonisolated struct RefineOutput: Sendable, Equatable {
    /// Words on the meeting clock, `localSpeaker` unique per window.
    var words: [RefinedWord]
    /// `model` of the last finished job.
    var model: String?
    /// What the server left out, as log lines.
    var notes: [String]
}

nonisolated final class NemotronRefiner: Sendable {
    /// The model line ora writes for a refined transcript (plus the Sortformer part).
    static let modelName = "nemotron-3.5-transcribe-30b-a4b-nvfp4"
    static let windowSeconds = 1_200.0

    struct Timing: Sendable {
        /// "No finished window within 30 minutes", counted from the first
        /// poll that reports the job running. Queue time is not counted.
        var windowTimeout: TimeInterval = 1_800
        /// Not in the contract: a job still queued this long after its
        /// upload is given up, so a stuck queue cannot hold every later
        /// refinement behind it for ever.
        var queueTimeout: TimeInterval = 10_800
        /// Not in the contract: this long without any answer from the
        /// gateway (only transient errors) is given up too.
        var silenceTimeout: TimeInterval = 1_800
        /// Wait before a poll when the gateway sent no Retry-After.
        var defaultPoll: TimeInterval = 5
        var minPoll: TimeInterval = 1
        var maxPoll: TimeInterval = 60
        /// Uploading a window: 429 (the key already has 2 unfetched jobs),
        /// 503 and transport errors are retried this many times in all.
        var submit = GatewayRetryPolicy(maxAttempts: 5, baseDelay: 5, maxDelay: 60, maxRetryAfter: 120)
    }

    typealias Sleep = @Sendable (TimeInterval) async throws -> Void

    private let log = Logger(subsystem: "studio.oio.muesli", category: "Nemotron")
    private let client: GatewayClient
    private let timing: Timing
    private let now: @Sendable () -> Date
    private let sleep: Sleep

    /// `now` and `sleep` are injectable so tests run the waits on a fake clock.
    init(client: GatewayClient,
         timing: Timing = Timing(),
         now: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping Sleep = { try await Task.sleep(for: .seconds($0)) }) {
        self.client = client
        self.timing = timing
        self.now = now
        self.sleep = sleep
    }

    /// Words with meeting-clock timestamps for the L+R mixdown of the whole
    /// recording. Throws on any failure (the caller keeps Parakeet).
    func transcribe(mic: [Float], system: [Float], language: String? = nil,
                    config: GatewayConfig,
                    progress: @Sendable (RefineProgress) -> Void = { _ in }) async throws -> RefineOutput {
        let frames = min(mic.count, system.count)
        let windows = TranscriptRefinement.windows(
            frames: frames, windowFrames: Int(Self.windowSeconds * TranscriptRefinement.sampleRate))
        var output = RefineOutput(words: [], model: nil, notes: [])
        for (index, range) in windows.enumerated() {
            let offset = Double(range.lowerBound) / TranscriptRefinement.sampleRate
            let mix = TranscriptRefinement.mixdown(mic: mic, system: system, range: range)
            // Pure digital silence (a channel that was never captured) makes
            // the model loop; there is nothing to hear in it anyway.
            guard TranscriptRefinement.rms(mix[...]) >= 1e-4 else { continue }
            let wav = WAVEncoder.mono16(mix)
            let result = try await runWindow(wav: wav, language: language, config: config) { phase in
                progress(RefineProgress(window: index + 1, total: windows.count, phase: phase))
            }
            // The server re-runs looping windows in pieces and leaves out what
            // still loops; a runaway repetition that got through anyway must
            // not replace a good live transcript.
            let seconds = Double(range.count) / TranscriptRefinement.sampleRate
            let heard = result.text.isEmpty ? result.words.map(\.text).joined(separator: " ") : result.text
            guard !TranscriptRefinement.isLooped(heard, duration: seconds) else {
                throw RefineError.jobFailed(reason: "looped")
            }
            output.model = result.model ?? output.model
            for word in result.words {
                let text = word.text.trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }
                output.words.append(RefinedWord(start: word.start + offset, end: word.end + offset,
                                                text: text,
                                                localSpeaker: "\(Int(offset))/\(word.speaker)"))
            }
            for skip in result.skipped {
                output.notes.append("\(MeetingTranscriptWriter.hms(offset + skip.start))–\(MeetingTranscriptWriter.hms(offset + skip.end)): left out (\(skip.reason))")
            }
        }
        for note in output.notes { log.info("\(note, privacy: .public)") }
        return output
    }

    /// One window: upload, then poll until done. Giving up after the
    /// upload (timeout, cancellation, a failed job, an unusable answer)
    /// cancels the job on the gateway.
    private func runWindow(wav: Data, language: String?, config: GatewayConfig,
                           phase: (RefineProgress.Phase) -> Void) async throws -> RefineJobResult {
        phase(.uploading)
        var attempt = 1
        var ticket: RefineJobTicket
        while true {
            do {
                ticket = try await client.createRefineJob(wav: wav, language: language, config: config)
                break
            } catch let error as GatewayError {
                guard error.isRetryable, attempt < timing.submit.maxAttempts else { throw error }
                try await sleep(timing.submit.delay(retry: attempt, retryAfter: error.retryAfter))
                attempt += 1
            }
        }

        do {
            return try await poll(ticket, config: config, phase: phase)
        } catch {
            // A 404 says the job is gone already; there is nothing to cancel.
            if error as? GatewayError != .http(status: 404) {
                await cancel(ticket.id, config: config)
            }
            throw error
        }
    }

    private func poll(_ ticket: RefineJobTicket, config: GatewayConfig,
                      phase: (RefineProgress.Phase) -> Void) async throws -> RefineJobResult {
        phase(.queued(position: nil))
        let uploaded = now()
        var lastAnswer = uploaded
        var runningSince: Date?
        var retryAfter = ticket.retryAfter
        var transientFailures = 0
        while true {
            let seconds = min(max(retryAfter ?? timing.defaultPoll, timing.minPoll), timing.maxPoll)
            let deadline = runningSince?.addingTimeInterval(timing.windowTimeout)
                ?? min(uploaded.addingTimeInterval(timing.queueTimeout),
                       lastAnswer.addingTimeInterval(timing.silenceTimeout))
            guard now().addingTimeInterval(seconds) <= deadline else { throw RefineError.timedOut }
            try await sleep(seconds)

            let status: RefineJobStatus
            do {
                status = try await client.refineJob(id: ticket.id, config: config)
            } catch let error as GatewayError where error.isRetryable {
                // The laptop changed network, or the gateway hiccuped: the
                // job is still running on the transcription server. Keep polling until the
                // deadline, backing off.
                transientFailures += 1
                retryAfter = error.retryAfter
                    ?? min(timing.defaultPoll * pow(2, Double(transientFailures - 1)), timing.maxPoll)
                continue
            }
            transientFailures = 0
            lastAnswer = now()
            retryAfter = status.retryAfter
            switch status.state {
            case .queued(let position):
                phase(.queued(position: position))
            case .running:
                if runningSince == nil { runningSince = now() }
                phase(.running)
            case .failed(let reason):
                throw RefineError.jobFailed(reason: reason)
            case .done(let result):
                return result
            }
        }
    }

    /// Best effort, and in a task of its own: the caller may be cancelled
    /// (the app is quitting), and a cancelled task cannot make a request.
    private func cancel(_ id: String, config: GatewayConfig) async {
        let client = self.client
        let log = self.log
        await Task.detached {
            do {
                try await client.cancelRefineJob(id: id, config: config)
            } catch {
                log.info("Could not cancel a refine job: \(String(describing: error), privacy: .public)")
            }
        }.value
    }
}
