//
//  TranscriptRefinement.swift
//  muesli
//
//  The app's half of the Nemotron refinement, ported from ora's
//  NemotronRefiner.swift (commit 941a6a2) with the model taken out: the pure
//  labelling and paragraph logic, reading the meeting WAV back, and the
//  mixdown that is uploaded. The model itself runs on the transcription server, behind the
//  gateway's refine jobs (docs/gateway-api.md, v1.1; `NemotronRefiner`).
//
//  Labels: Nemotron's own speaker IDs are local to one window, so each local
//  speaker is labelled as a whole: `You` when most of its words are louder
//  on the (echo-gated) mic channel, otherwise the live Sortformer speaker
//  overlapping its words the most. Sortformer IDs are global for the meeting,
//  so labels stay consistent across windows of any meeting length.
//

import Foundation

nonisolated struct RefinedWord: Sendable, Equatable {
    var start: Double
    var end: Double
    var text: String
    /// Window-local Nemotron speaker key, e.g. "1200/0".
    var localSpeaker: String
}

nonisolated struct RefinedSegment: Sendable, Equatable {
    var start: Double
    var end: Double
    var label: String
    var text: String
}

/// Pure labelling/paragraph logic, unit-testable without a gateway.
nonisolated enum TranscriptRefinement {
    static let sampleRate = 16_000.0

    /// True when the output is a runaway repetition rather than speech:
    /// faster than anyone talks (>400 words/min) or one 1–4-word phrase
    /// repeated 16+ times in a row near the end. The gateway already re-runs
    /// looping windows in pieces; the app keeps this as a last check on what
    /// comes back.
    static func isLooped(_ text: String, duration: Double) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if Double(words.count) > 400 * max(duration, 60) / 60 { return true }
        let tail = Array(words.suffix(400))
        for n in 1...4 where tail.count >= n * 16 {
            var repeats = 1
            var i = tail.count - n
            while i - n >= 0, Array(tail[(i - n)..<i]) == Array(tail[i..<(i + n)]) {
                repeats += 1
                i -= n
            }
            if repeats >= 16 { return true }
        }
        return false
    }

    static func rms(_ x: ArraySlice<Float>) -> Float {
        guard !x.isEmpty else { return 0 }
        var sum: Float = 0
        for v in x { sum += v * v }
        return (sum / Float(x.count)).squareRoot()
    }

    /// Labels every word, then smooths short runs and names remote speakers.
    /// `mic`/`system` are the two 16 kHz channels on the meeting clock.
    static func label(words: [RefinedWord], mic: [Float], system: [Float],
                      spans: [SpeakerSpan]) -> [(word: RefinedWord, label: String)] {
        var count: [String: Int] = [:]
        var micVotes: [String: Int] = [:]
        var overlap: [String: [Int: Double]] = [:]
        for w in words {
            count[w.localSpeaker, default: 0] += 1
            let a = max(0, Int((w.start - 0.05) * sampleRate))
            let b = Int((w.end + 0.05) * sampleRate)
            if rms(slice(mic, a, b)) > rms(slice(system, a, b)) {
                micVotes[w.localSpeaker, default: 0] += 1
            }
            for s in spans {
                let o = min(w.end, s.end) - max(w.start, s.start)
                if o > 0 { overlap[w.localSpeaker, default: [:]][s.speaker, default: 0] += o }
            }
        }
        // nil = remote but unattributable
        var local: [String: Int?] = [:]
        let you = -1
        for (key, n) in count {
            if micVotes[key, default: 0] * 2 > n {
                local[key] = you
            } else if let best = overlap[key]?.max(by: { $0.value < $1.value }) {
                local[key] = best.key
            } else {
                local[key] = .some(nil)
            }
        }
        var ids: [Int?] = words.map { local[$0.localSpeaker] ?? nil }

        // Runs shorter than 3 words adopt a neighbour's label (no flicker).
        var runs: [(id: Int?, range: Range<Int>)] = []
        for (i, id) in ids.enumerated() {
            if let last = runs.last, last.id == id {
                runs[runs.count - 1].range = last.range.lowerBound..<(i + 1)
            } else {
                runs.append((id, i..<(i + 1)))
            }
        }
        if runs.count > 1 {
            for (r, run) in runs.enumerated() where run.range.count < 3 {
                let neighbour = r > 0 ? runs[r - 1].id : runs[r + 1].id
                for i in run.range { ids[i] = neighbour }
            }
        }

        let remote = Set(ids.compactMap { $0 }.filter { $0 != you })
        func name(_ id: Int?) -> String {
            guard let id else { return remote.count <= 1 ? "Them" : "Unknown" }
            if id == you { return "You" }
            return remote.count <= 1 ? "Them" : "Speaker \(id + 1)"
        }
        return zip(words, ids).map { ($0, name($1)) }
    }

    /// Consecutive same-label words within a 3 s gap become one segment
    /// (the same rule MeetingTranscriptWriter uses for paragraphs).
    static func segments(_ labelled: [(word: RefinedWord, label: String)]) -> [RefinedSegment] {
        var out: [RefinedSegment] = []
        for (w, label) in labelled {
            if var last = out.last, last.label == label, w.start - last.end < 3 {
                last.end = w.end
                last.text += " " + w.text
                out[out.count - 1] = last
            } else {
                out.append(RefinedSegment(start: w.start, end: w.end, label: label, text: w.text))
            }
        }
        return out.map {
            var s = $0
            s.text = s.text
                .replacingOccurrences(of: #"\s+([,.!?;:])"#, with: "$1", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return s
        }
    }

    private static func slice(_ x: [Float], _ a: Int, _ b: Int) -> ArraySlice<Float> {
        let lo = min(max(0, a), x.count), hi = min(max(lo, b), x.count)
        return x[lo..<hi]
    }

    /// Reads muesli's own meeting WAV (16-bit stereo, 16 kHz, 44-byte header:
    /// L = gated mic, R = system audio).
    static func readMeetingWAV(_ url: URL) throws -> (mic: [Float], system: [Float]) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count > 44 else { return ([], []) }
        let frames = (data.count - 44) / 4
        var mic = [Float](repeating: 0, count: frames)
        var system = [Float](repeating: 0, count: frames)
        data.withUnsafeBytes { raw in
            for i in 0..<frames {
                let l = raw.loadUnaligned(fromByteOffset: 44 + i * 4, as: Int16.self)
                let r = raw.loadUnaligned(fromByteOffset: 44 + i * 4 + 2, as: Int16.self)
                mic[i] = Float(Int16(littleEndian: l)) / 32_767
                system[i] = Float(Int16(littleEndian: r)) / 32_767
            }
        }
        return (mic, system)
    }

    /// The L+R mixdown of frames `range` (clamped to what both channels
    /// have): what one refine window uploads.
    static func mixdown(mic: [Float], system: [Float], range: Range<Int>) -> [Float] {
        let frames = min(mic.count, system.count)
        let lo = min(max(0, range.lowerBound), frames)
        let hi = min(max(lo, range.upperBound), frames)
        var mix = [Float](repeating: 0, count: hi - lo)
        for i in lo..<hi { mix[i - lo] = (mic[i] + system[i]) / 2 }
        return mix
    }

    /// Frame ranges of the windows a recording of `frames` frames is cut
    /// into: `windowFrames` each, the last one shorter.
    static func windows(frames: Int, windowFrames: Int) -> [Range<Int>] {
        guard frames > 0, windowFrames > 0 else { return [] }
        return stride(from: 0, to: frames, by: windowFrames).map { $0..<min(frames, $0 + windowFrames) }
    }
}
