//
//  DiarizationWorker.swift
//  muesli
//
//  The one model muesli runs locally (transcription itself happens on the
//  gateway). Owns the streaming Sortformer diarization model and is its sole
//  caller, so Metal work is serialized and the streaming state
//  (arrival-order speaker cache) is never touched concurrently. Best-effort
//  by design — any failure just stops spans from growing; MeetingSession
//  falls back to plain "Them" labels.
//

import Foundation
import MLX
import MLXAudioVAD
import os

actor DiarizationWorker {
    static let modelId = "mlx-community/diar_streaming_sortformer_4spk-v2.1-fp16"

    private let log = Logger(subsystem: "studio.oio.muesli", category: "Diarization")
    private var model: SortformerModel?
    private var state: StreamingState?
    private var spans: [SpeakerSpan] = []
    private var failed = false
    private var loading: Task<Void, Error>?

    var isLoaded: Bool { model != nil }
    var isAvailable: Bool { model != nil && !failed }

    /// Downloads weights (236 MB) on first call. Safe to call repeatedly and
    /// concurrently: callers share one in-flight load (actors are reentrant
    /// across the await, so a plain nil check would download twice).
    func load() async throws {
        guard model == nil else { return }
        if let loading { return try await loading.value }
        let task = Task { try await self.fetchModel() }
        loading = task
        defer { loading = nil }
        try await task.value
    }

    private func fetchModel() async throws {
        let m = try await SortformerModel.fromPretrained(Self.modelId)
        model = m
        state = m.initStreamingState()
    }

    /// Feed the next block of 16 kHz mono system audio (arrival order matters —
    /// the streaming state assumes contiguity). Returns all spans so far on the
    /// global meeting clock.
    func feed(_ samples: [Float]) async -> [SpeakerSpan] {
        guard !failed, let model, let state, !samples.isEmpty else { return spans }
        do {
            let (output, newState) = try await model.feed(chunk: MLXArray(samples), state: state)
            self.state = newState
            merge(output.segments.map {
                SpeakerSpan(start: Double($0.start), end: Double($0.end), speaker: $0.speaker)
            })
        } catch {
            log.error("Sortformer feed failed: \(error.localizedDescription, privacy: .public)")
            // Streaming state cannot skip a failed block and remain on the
            // meeting clock. Permanently degrade this session to `Them`.
            failed = true
            self.state = nil
            spans = []
        }
        return spans
    }

    func allSpans() -> [SpeakerSpan] { spans }

    func reset() {
        state = model?.initStreamingState()
        spans = []
        failed = false
    }

    /// Coalesce adjacent same-speaker spans (gap < 0.25 s) so the list stays
    /// small over a long meeting.
    private func merge(_ new: [SpeakerSpan]) {
        for span in new {
            if var last = spans.last, last.speaker == span.speaker,
               span.start - last.end < 0.25 {
                last.end = max(last.end, span.end)
                spans[spans.count - 1] = last
            } else {
                spans.append(span)
            }
        }
    }
}
