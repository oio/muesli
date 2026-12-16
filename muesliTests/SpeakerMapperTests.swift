//
//  SpeakerMapperTests.swift
//  muesliTests
//

import Testing
@testable import muesli

struct SpeakerMapperTests {
    let spans = [
        SpeakerSpan(start: 0, end: 10, speaker: 0),
        SpeakerSpan(start: 10, end: 14, speaker: 1),
        SpeakerSpan(start: 14, end: 30, speaker: 0),
    ]

    @Test func picksMaxOverlapSpeaker() {
        #expect(SpeakerMapper.speaker(forStart: 9, end: 13, in: spans, previous: nil) == 1)
    }

    @Test func fullyInsideSpan() {
        #expect(SpeakerMapper.speaker(forStart: 2, end: 5, in: spans, previous: nil) == 0)
    }

    @Test func gapInheritsPrevious() {
        #expect(SpeakerMapper.speaker(forStart: 40, end: 45, in: spans, previous: 1) == 1)
    }

    @Test func gapWithoutPreviousIsNil() {
        #expect(SpeakerMapper.speaker(forStart: 40, end: 45, in: spans, previous: nil) == nil)
    }

    @Test func emptySpansInheritPrevious() {
        #expect(SpeakerMapper.speaker(forStart: 0, end: 1, in: [], previous: 2) == 2)
    }
}

struct SpeakerAttributionTests {
    private let tenWords = "one two three four five six seven eight nine ten"

    @Test func splitsSentenceAtSpanBoundary() {
        // 10 words over 10 s; speaker 0 owns the first 6 s, speaker 1 the rest.
        let spans = [
            SpeakerSpan(start: 0, end: 6, speaker: 0),
            SpeakerSpan(start: 6, end: 10, speaker: 1),
        ]
        let out = SpeakerMapper.attribute(text: tenWords, start: 0, end: 10,
                                          in: spans, previous: nil)
        #expect(out.count == 2)
        #expect(out[0].speaker == 0)
        #expect(out[0].text == "one two three four five six")
        #expect(out[1].speaker == 1)
        #expect(out[1].text == "seven eight nine ten")
        #expect(out[0].end == out[1].start)
    }

    @Test func shortFlickerRunIsSmoothedAway() {
        // A single word briefly mapping to another speaker must not split.
        let spans = [
            SpeakerSpan(start: 0, end: 4, speaker: 0),
            SpeakerSpan(start: 4, end: 5, speaker: 1),
            SpeakerSpan(start: 5, end: 10, speaker: 0),
        ]
        let out = SpeakerMapper.attribute(text: tenWords, start: 0, end: 10,
                                          in: spans, previous: nil)
        #expect(out.count == 1)
        #expect(out[0].speaker == 0)
        #expect(out[0].text == tenWords)
    }

    @Test func leadingShortRunAdoptsFollowingSpeaker() {
        let spans = [
            SpeakerSpan(start: 0, end: 2, speaker: 1),
            SpeakerSpan(start: 2, end: 10, speaker: 0),
        ]
        let out = SpeakerMapper.attribute(text: tenWords, start: 0, end: 10,
                                          in: spans, previous: nil)
        #expect(out.count == 1)
        #expect(out[0].speaker == 0)
    }

    @Test func noSpansYieldSingleSegmentWithPreviousSpeaker() {
        let out = SpeakerMapper.attribute(text: "hello there", start: 0, end: 2,
                                          in: [], previous: 2)
        #expect(out == [AttributedSegment(text: "hello there", start: 0, end: 2, speaker: 2)])
    }

    @Test func singleWordNeverSplits() {
        let spans = [SpeakerSpan(start: 0, end: 1, speaker: 0)]
        let out = SpeakerMapper.attribute(text: "yeah", start: 0, end: 1,
                                          in: spans, previous: nil)
        #expect(out.count == 1)
        #expect(out[0].speaker == 0)
    }
}
