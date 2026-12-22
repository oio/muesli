//
//  MeetingRecapper.swift
//  muesli
//
//  The recap at the top of a transcript: a short summary, the topics, the
//  decisions, the open questions and who does what. A language model behind
//  the gateway writes it (docs/gateway-api.md, "v1.3: recap jobs"); nothing
//  runs on the Mac. This is the client side:
//
//  - once the transcript is settled (refined, or the live one when the
//    refinement is off or failed), its speech is sent as one job;
//  - the job is polled, waiting the gateway's Retry-After between polls,
//    until it is done or failed. The model can be a long time coming (the
//    server may wait for memory before it starts), so the limits are wide;
//  - a job the app gives up on is cancelled (DELETE);
//  - any failure throws and the transcript stays as it is.
//
//  The gateway writes the prompt and renders the notes to Markdown; the app
//  puts that under `## Recap` (`MeetingTranscriptWriter.setRecap`).
//

import Foundation
import os

nonisolated enum RecapError: Error, Equatable, Sendable {
    /// The job ended as `failed` (`model_error`, `timeout`, `upstream_unavailable`).
    case jobFailed(reason: String)
    /// No recap within the time limit.
    case timedOut
    /// Too little was said to make notes of.
    case nothingToRecap
}

nonisolated final class MeetingRecapper: Sendable {
    /// Fewer words than this are not worth a model run ("hello, can you hear me").
    static let minimumWords = 30
    /// Added under a recap made from a part of a very long transcript.
    static let truncatedNote =
        "_This meeting was too long to read whole: the recap is made from its start, middle and end._"

    struct Timing: Sendable {
        /// Counted from the first poll that reports the job running. The
        /// gateway gives the model 30 minutes.
        var runTimeout: TimeInterval = 2_100
        /// A job still queued this long after it was sent is given up.
        var queueTimeout: TimeInterval = 10_800
        /// This long without any answer from the gateway is given up too.
        var silenceTimeout: TimeInterval = 1_800
        /// Wait before a poll when the gateway sent no Retry-After.
        var defaultPoll: TimeInterval = 5
        var minPoll: TimeInterval = 1
        var maxPoll: TimeInterval = 60
        /// Sending the transcript: 429, 503 and transport errors are retried
        /// this many times in all.
        var submit = GatewayRetryPolicy(maxAttempts: 5, baseDelay: 5, maxDelay: 60, maxRetryAfter: 300)
    }

    typealias Sleep = @Sendable (TimeInterval) async throws -> Void

    private let log = Logger(subsystem: "studio.oio.muesli", category: "Recap")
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

    /// The recap of `transcript` (speech lines, as in the file) as Markdown
    /// for under `## Recap`. Throws on any failure.
    func recap(transcript: String, title: String? = nil, project: String? = nil,
               language: String? = nil, config: GatewayConfig) async throws -> String {
        let words = transcript.split(whereSeparator: \.isWhitespace).count
        guard words >= Self.minimumWords else { throw RecapError.nothingToRecap }

        // A quit while this request is on its way can leave a job on the
        // gateway that nobody fetches or cancels (there is no id yet). It
        // holds one of the key's two places until it expires there, an hour
        // at most; the next launch's recap uses the other, and a 429 for a
        // full key is retried below.
        var attempt = 1
        var ticket: RecapJobTicket
        while true {
            do {
                ticket = try await client.createRecapJob(transcript: transcript, title: title,
                                                         project: project, language: language,
                                                         config: config)
                break
            } catch let error as GatewayError {
                guard error.isRetryable, attempt < timing.submit.maxAttempts else { throw error }
                try await sleep(timing.submit.delay(retry: attempt, retryAfter: error.retryAfter))
                attempt += 1
            }
        }

        let result: RecapJobResult
        do {
            result = try await poll(ticket, config: config)
        } catch {
            // A 404 says the job is gone already; there is nothing to cancel.
            if error as? GatewayError != .http(status: 404) {
                await cancel(ticket.id, config: config)
            }
            throw error
        }
        let markdown = result.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.truncated ? "\(markdown)\n\n\(Self.truncatedNote)" : markdown
    }

    private func poll(_ ticket: RecapJobTicket, config: GatewayConfig) async throws -> RecapJobResult {
        let sent = now()
        var lastAnswer = sent
        var runningSince: Date?
        var retryAfter = ticket.retryAfter
        var transientFailures = 0
        while true {
            let seconds = min(max(retryAfter ?? timing.defaultPoll, timing.minPoll), timing.maxPoll)
            let deadline = runningSince?.addingTimeInterval(timing.runTimeout)
                ?? min(sent.addingTimeInterval(timing.queueTimeout),
                       lastAnswer.addingTimeInterval(timing.silenceTimeout))
            guard now().addingTimeInterval(seconds) <= deadline else { throw RecapError.timedOut }
            try await sleep(seconds)

            let status: RecapJobStatus
            do {
                status = try await client.recapJob(id: ticket.id, config: config)
            } catch let error as GatewayError where error.isRetryable {
                // The laptop changed network, or the gateway hiccuped: the
                // job goes on. Keep polling until the deadline, backing off.
                transientFailures += 1
                retryAfter = error.retryAfter
                    ?? min(timing.defaultPoll * pow(2, Double(transientFailures - 1)), timing.maxPoll)
                continue
            }
            transientFailures = 0
            lastAnswer = now()
            retryAfter = status.retryAfter
            switch status.state {
            case .queued:
                break
            case .running:
                if runningSince == nil { runningSince = now() }
            case .failed(let reason):
                throw RecapError.jobFailed(reason: reason)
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
                try await client.cancelRecapJob(id: id, config: config)
            } catch {
                log.info("Could not cancel a recap job: \(String(describing: error), privacy: .public)")
            }
        }.value
    }
}

extension MeetingTranscriptWriter {
    /// Ask `recapper` for a recap of this finished transcript and put it at
    /// the top of the file. Throws when no recap could be made, and then
    /// nothing on disk has changed. Otherwise returns what `setRecap` did
    /// with each file: one of them can have the recap while another could
    /// not be written or was left to the user.
    @MainActor
    @discardableResult
    func addRecap(using recapper: MeetingRecapper, config: GatewayConfig) async throws -> RecapWrite {
        let markdown = try await recapper.recap(transcript: recapSource(), title: title,
                                                project: project, config: config)
        return setRecap(markdown)
    }
}
