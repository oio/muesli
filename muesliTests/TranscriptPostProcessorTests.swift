//
//  TranscriptPostProcessorTests.swift
//  muesliTests
//

import Testing
@testable import muesli

struct HallucinationFilterTests {
    @Test func cyrillicFragmentDropped() {
        #expect(TranscriptPostProcessor.isLikelyHallucination("Мультский.", duration: 0.3))
    }

    @Test func cyrillicTwoWordFragmentDroppedEvenAtNormalDuration() {
        #expect(TranscriptPostProcessor.isLikelyHallucination("Ала сборра.", duration: 1.0))
    }

    @Test func shortUnknownLoneWordDropped() {
        #expect(TranscriptPostProcessor.isLikelyHallucination("- Nie.", duration: 0.3))
    }

    @Test func backchannelsKeptEvenWhenShort() {
        #expect(!TranscriptPostProcessor.isLikelyHallucination("Yeah.", duration: 0.2))
        #expect(!TranscriptPostProcessor.isLikelyHallucination("Okay.", duration: 0.2))
        #expect(!TranscriptPostProcessor.isLikelyHallucination("Mm-hmm.", duration: 0.3))
    }

    @Test func loneWordAtNormalDurationKept() {
        #expect(!TranscriptPostProcessor.isLikelyHallucination("Absolutely.", duration: 0.8))
    }

    @Test func normalSentenceKept() {
        #expect(!TranscriptPostProcessor.isLikelyHallucination("I think that's a great idea.", duration: 2.0))
    }

    @Test func fullForeignScriptSentenceKept() {
        // A genuine language switch produces sentences, not fragments.
        #expect(!TranscriptPostProcessor.isLikelyHallucination(
            "Это настоящее предложение на русском языке.", duration: 3.0))
    }

    @Test func emptyAndPunctuationOnlyDropped() {
        #expect(TranscriptPostProcessor.isLikelyHallucination("  ", duration: 1.0))
        #expect(TranscriptPostProcessor.isLikelyHallucination("—", duration: 1.0))
    }
}
