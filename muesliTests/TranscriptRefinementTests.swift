//
//  TranscriptRefinementTests.swift
//  muesliTests
//

import Foundation
import Testing
@testable import muesli

struct TranscriptRefinementTests {
    private let sr = 16_000

    /// 0.5 amplitude where `loud` is true, silence elsewhere, for `seconds` s.
    private func channel(seconds: Int, loud: (Int) -> Bool) -> [Float] {
        (0..<(seconds * sr)).map { loud($0 / sr) ? 0.5 : 0 }
    }

    private func word(_ start: Double, _ text: String, _ speaker: String) -> RefinedWord {
        RefinedWord(start: start, end: start + 0.4, text: text, localSpeaker: speaker)
    }

    // MARK: loops

    @Test func normalSpeechIsNotALoop() {
        let text = Array(repeating: "we should ship the prototype on friday and then review", count: 20)
            .joined(separator: " ")
        #expect(!TranscriptRefinement.isLooped(text, duration: 120))
    }

    @Test func repeatedWordIsALoop() {
        let text = "okay so " + Array(repeating: "to", count: 50).joined(separator: " ")
        #expect(TranscriptRefinement.isLooped(text, duration: 600))
    }

    @Test func repeatedPhraseIsALoop() {
        let text = Array(repeating: "thank you so much", count: 20).joined(separator: " ")
        #expect(TranscriptRefinement.isLooped(text, duration: 600))
    }

    @Test func impossibleSpeakingRateIsALoop() {
        let text = (0..<5_000).map { "w\($0)" }.joined(separator: " ")
        #expect(TranscriptRefinement.isLooped(text, duration: 300))
    }

    // MARK: labelling

    @Test func micDominantSpeakerIsYouAndRemoteFollowsSortformer() {
        // You talk 0–4 s (mic), remote speaker 1 talks 5–9 s (system).
        let mic = channel(seconds: 10) { $0 < 4 }
        let system = channel(seconds: 10) { $0 >= 5 }
        let words = [word(0.5, "hello", "0/0"), word(1.5, "there", "0/0"), word(2.5, "team", "0/0"),
                     word(5.5, "hi", "0/1"), word(6.5, "good", "0/1"), word(7.5, "morning", "0/1")]
        let spans = [SpeakerSpan(start: 0, end: 4, speaker: 0),  // echo-free remote spans
                     SpeakerSpan(start: 5, end: 9, speaker: 1)]
        let labels = TranscriptRefinement.label(words: words, mic: mic, system: system, spans: spans).map(\.label)
        // Only one remote speaker in the meeting collapses to "Them", as live finalize does.
        #expect(labels == ["You", "You", "You", "Them", "Them", "Them"])
    }

    @Test func twoRemoteSpeakersKeepSortformerNumbering() {
        let mic = channel(seconds: 12) { _ in false }
        let system = channel(seconds: 12) { _ in true }
        let words = [word(0.5, "a", "0/0"), word(1.5, "b", "0/0"), word(2.5, "c", "0/0"),
                     word(6.5, "d", "0/1"), word(7.5, "e", "0/1"), word(8.5, "f", "0/1")]
        let spans = [SpeakerSpan(start: 0, end: 4, speaker: 2), SpeakerSpan(start: 6, end: 10, speaker: 0)]
        let labels = TranscriptRefinement.label(words: words, mic: mic, system: system, spans: spans).map(\.label)
        #expect(labels == ["Speaker 3", "Speaker 3", "Speaker 3", "Speaker 1", "Speaker 1", "Speaker 1"])
    }

    @Test func shortRunsAdoptNeighbourLabel() {
        let mic = channel(seconds: 10) { _ in false }
        let system = channel(seconds: 10) { _ in true }
        // Local speaker "0/9" says one word in the middle of speaker 0's turn.
        let words = [word(0.5, "a", "0/0"), word(1.0, "b", "0/0"), word(1.5, "c", "0/0"),
                     word(2.0, "x", "0/9"),
                     word(2.5, "d", "0/0"), word(3.0, "e", "0/0"), word(3.5, "f", "0/0")]
        let spans = [SpeakerSpan(start: 0, end: 1.9, speaker: 0), SpeakerSpan(start: 1.95, end: 2.5, speaker: 1),
                     SpeakerSpan(start: 2.5, end: 4, speaker: 0), SpeakerSpan(start: 8, end: 9, speaker: 1)]
        let labels = TranscriptRefinement.label(words: words, mic: mic, system: system, spans: spans).map(\.label)
        // The stray word is absorbed; with one remote speaker left, everything is "Them".
        #expect(Set(labels) == ["Them"])
    }

    @Test func noDiarizationFallsBackToThem() {
        let mic = channel(seconds: 4) { _ in false }
        let system = channel(seconds: 4) { _ in true }
        let words = [word(0.5, "a", "0/0"), word(1.0, "b", "0/0"), word(1.5, "c", "0/0")]
        let labels = TranscriptRefinement.label(words: words, mic: mic, system: system, spans: []).map(\.label)
        #expect(labels == ["Them", "Them", "Them"])
    }

    // MARK: segments

    @Test func segmentsMergeWithinGapAndTidyPunctuation() {
        let w = [word(0, "Hello", "0/0"), word(0.5, ",", "0/0"), word(1, "team", "0/0"),
                 word(10, "Next", "0/0")]
        let segs = TranscriptRefinement.segments(w.map { ($0, "You") })
        #expect(segs.count == 2)
        #expect(segs[0].text == "Hello, team")
        #expect(segs[1].start == 10)
    }

    // MARK: WAV

    @Test func readsMeetingStereoWAV() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("refine-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try MeetingAudioWriter(wavURL: url)
        try writer.append(mic: [0.5, 0, -0.5], system: [0, 0.25, 0])
        try writer.flush()
        let (mic, system) = try TranscriptRefinement.readMeetingWAV(url)
        #expect(mic.count == 3 && system.count == 3)
        #expect(abs(mic[0] - 0.5) < 0.001 && abs(mic[2] + 0.5) < 0.001)
        #expect(abs(system[1] - 0.25) < 0.001)
        writer.cancel()
    }

    // MARK: windows and mixdown (muesli: what one refine job uploads)

    @Test func windowsCutTheRecordingWithAShorterLastOne() {
        #expect(TranscriptRefinement.windows(frames: 0, windowFrames: 10).isEmpty)
        #expect(TranscriptRefinement.windows(frames: 10, windowFrames: 10) == [0..<10])
        #expect(TranscriptRefinement.windows(frames: 25, windowFrames: 10) == [0..<10, 10..<20, 20..<25])
    }

    @Test func mixdownAveragesBothChannelsOverTheCommonLength() {
        let mix = TranscriptRefinement.mixdown(mic: [0.5, 0, -0.5, 1], system: [0.5, 0.5, 0.5], range: 1..<9)
        #expect(mix == [0.25, 0])
    }
}
