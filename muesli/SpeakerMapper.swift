//
//  SpeakerMapper.swift
//  muesli
//
//  Maps diarization speaker spans onto transcribed sentences by temporal
//  overlap. Inheriting the previous speaker across a gap prevents brief STT
//  and diarization misalignments from making labels flicker.
//

import Foundation

nonisolated struct SpeakerSpan: Sendable, Equatable {
    var start: Double
    var end: Double
    var speaker: Int
}

nonisolated struct AttributedSegment: Sendable, Equatable {
    var text: String
    var start: Double
    var end: Double
    var speaker: Int?
}

nonisolated enum SpeakerMapper {
    static func speaker(
        forStart start: Double,
        end: Double,
        in spans: [SpeakerSpan],
        previous: Int?
    ) -> Int? {
        var overlapBySpeaker: [Int: Double] = [:]
        for span in spans {
            let overlap = min(end, span.end) - max(start, span.start)
            if overlap > 0 {
                overlapBySpeaker[span.speaker, default: 0] += overlap
            }
        }
        if let best = overlapBySpeaker.max(by: { $0.value < $1.value }) {
            return best.key
        }
        return previous
    }

    /// Splits a transcribed sentence at diarization speaker boundaries, so a
    /// question and its answer that Parakeet glued into one run-on "sentence"
    /// don't get attributed to a single speaker. Parakeet's public API only
    /// exposes sentence-level timing, so word times are synthesized by even
    /// interpolation across [start, end] — the same trick anarlog ships as
    /// retime_words; boundary error is ±1–2 words, far better than losing
    /// the whole handoff. Runs shorter than `minRunWords` adopt a neighbor's
    /// speaker so span noise can't shred a sentence into one-word flicker.
    static func attribute(
        text: String,
        start: Double,
        end: Double,
        in spans: [SpeakerSpan],
        previous: Int?,
        minRunWords: Int = 3
    ) -> [AttributedSegment] {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count > 1, end > start, !spans.isEmpty else {
            let single = speaker(forStart: start, end: end, in: spans, previous: previous)
            return [AttributedSegment(text: text, start: start, end: end, speaker: single)]
        }

        let wordDuration = (end - start) / Double(words.count)
        var speakers: [Int?] = []
        var carried = previous
        for index in words.indices {
            let wordStart = start + Double(index) * wordDuration
            let mapped = speaker(forStart: wordStart, end: wordStart + wordDuration,
                                 in: spans, previous: carried)
            speakers.append(mapped)
            carried = mapped ?? carried
        }

        // Smooth: a run shorter than minRunWords adopts the previous run's
        // speaker (or the following run's, at the sentence start).
        var index = 0
        while index < speakers.count {
            var runEnd = index
            while runEnd < speakers.count, speakers[runEnd] == speakers[index] { runEnd += 1 }
            if runEnd - index < minRunWords {
                if index > 0 {
                    for k in index..<runEnd { speakers[k] = speakers[index - 1] }
                } else if runEnd < speakers.count {
                    for k in index..<runEnd { speakers[k] = speakers[runEnd] }
                }
            }
            index = runEnd
        }

        var result: [AttributedSegment] = []
        var runStart = 0
        for boundary in 1...words.count
        where boundary == words.count || speakers[boundary] != speakers[runStart] {
            result.append(AttributedSegment(
                text: words[runStart..<boundary].joined(separator: " "),
                start: start + Double(runStart) * wordDuration,
                end: start + Double(boundary) * wordDuration,
                speaker: speakers[runStart]
            ))
            runStart = boundary
        }
        return result
    }
}
