//
//  MeetingAudioTimelineTests.swift
//  muesliTests
//

import Testing
@testable import muesli

struct MeetingAudioTimelineTests {
    /// The regression that motivated the carry-queue design: two live
    /// channels delivering with opposite buffer phase must reassemble
    /// byte-perfectly, with zero inserted silence and no clock inflation.
    @Test func antiPhaseJitterInsertsNoSilenceAndNoDrift() {
        var timeline = MeetingAudioTimeline()
        var micOut: [Float] = []
        var systemOut: [Float] = []
        var delivered = 0
        for i in 0..<40 {
            let micCount = i % 2 == 0 ? 4_100 : 3_900
            let systemCount = i % 2 == 0 ? 3_900 : 4_100
            delivered += micCount
            let out = timeline.align(
                mic: [Float](repeating: 0.1, count: micCount),
                system: [Float](repeating: 0.2, count: systemCount),
                elapsed: Double(i + 1) * 0.25
            )
            micOut += out.mic
            systemOut += out.system
        }
        let tail = timeline.flush()
        micOut += tail.mic
        systemOut += tail.system

        #expect(micOut.count == delivered)
        #expect(systemOut.count == delivered)
        #expect(micOut.allSatisfy { $0 == 0.1 })        // no zeros ever inserted
        #expect(systemOut.allSatisfy { $0 == 0.2 })
        #expect(timeline.sampleCount == delivered)      // clock == real samples
    }

    @Test func briefOneTickGapIsAbsorbedNotPadded() {
        var timeline = MeetingAudioTimeline()
        _ = timeline.align(
            mic: [Float](repeating: 0.1, count: 4_000),
            system: [Float](repeating: 0.2, count: 4_000),
            elapsed: 0.25
        )
        // System misses one tick entirely (buffer phase), mic keeps flowing.
        let second = timeline.align(
            mic: [Float](repeating: 0.1, count: 4_000),
            system: [],
            elapsed: 0.5
        )
        #expect(second.mic.isEmpty)
        #expect(second.system.isEmpty)
        // The late system samples arrive next tick — nothing was padded.
        let third = timeline.align(
            mic: [Float](repeating: 0.1, count: 4_000),
            system: [Float](repeating: 0.2, count: 8_000),
            elapsed: 0.75
        )
        #expect(third.mic.count == 8_000)
        #expect(third.mic.allSatisfy { $0 == 0.1 })
        #expect(third.system.allSatisfy { $0 == 0.2 })
    }

    @Test func stalledChannelGetsContiguousSilenceAfterThreshold() {
        var timeline = MeetingAudioTimeline()
        var micOut: [Float] = []
        var systemOut: [Float] = []
        // System delivers only on the first tick; mic keeps flowing 0.25 s/tick.
        for i in 0..<12 {
            let out = timeline.align(
                mic: [Float](repeating: 0.1, count: 4_000),
                system: i == 0 ? [Float](repeating: 0.2, count: 4_000) : [],
                elapsed: Double(i + 1) * 0.25
            )
            micOut += out.mic
            systemOut += out.system
        }
        let tail = timeline.flush()
        micOut += tail.mic
        systemOut += tail.system

        // Every delivered mic sample emitted, none padded.
        #expect(micOut.count == 12 * 4_000)
        #expect(micOut.allSatisfy { $0 == 0.1 })
        // System: its real 4 000 samples first, then contiguous zeros.
        #expect(systemOut.count == micOut.count)
        #expect(Array(systemOut.prefix(4_000)).allSatisfy { $0 == 0.2 })
        #expect(systemOut.dropFirst(4_000).allSatisfy { $0 == 0 })
    }

    @Test func bothStalledChannelsAdvanceOnWallClockAfterThreshold() {
        var timeline = MeetingAudioTimeline()
        // Under the stall threshold: nothing emitted yet.
        let early = timeline.align(mic: [], system: [], elapsed: 0.5)
        #expect(early.mic.isEmpty)
        #expect(timeline.sampleCount == 0)
        // Past it: catch up to the wall clock with pure silence.
        let late = timeline.align(mic: [], system: [], elapsed: 2.0)
        #expect(late.mic.count == 32_000)
        #expect(late.mic.allSatisfy { $0 == 0 })
        #expect(late.system.count == 32_000)
        #expect(timeline.sampleCount == 32_000)
    }

    @Test func flushEmitsQueuedTailsPaddedToEqualLength() {
        var timeline = MeetingAudioTimeline()
        _ = timeline.align(
            mic: [Float](repeating: 0.1, count: 1_000),
            system: [Float](repeating: 0.2, count: 400),
            elapsed: 0.25
        )
        // 400 frames emitted; mic still queues 600.
        let tail = timeline.flush()
        #expect(tail.mic.count == 600)
        #expect(tail.system.count == 600)
        #expect(tail.mic.allSatisfy { $0 == 0.1 })
        #expect(tail.system.allSatisfy { $0 == 0 })
        #expect(timeline.sampleCount == 1_000)
    }
}
