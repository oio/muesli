//
//  VocabularyTests.swift
//  muesliTests
//

import Foundation
import Testing
@testable import muesli

struct VocabularyEngineTests {
    private func rule(_ p: String, _ r: String, enabled: Bool = true) -> VocabRule {
        VocabRule(phrase: p, replacement: r, enabled: enabled)
    }

    @Test func replacesWholeWordCaseInsensitively() {
        let out = TranscriptPostProcessor.applyingVocabulary(
            "send it to Clod now", rules: [rule("clod", "Claude")])
        #expect(out == "send it to Claude now")
    }

    @Test func doesNotReplaceInsideWords() {
        let out = TranscriptPostProcessor.applyingVocabulary(
            "clodhopper", rules: [rule("clod", "Claude")])
        #expect(out == "clodhopper")
    }

    @Test func multiWordPhrasesMatch() {
        let out = TranscriptPostProcessor.applyingVocabulary(
            "open the muesli app", rules: [rule("muesli app", "muesli.app")])
        #expect(out == "open the muesli.app")
    }

    @Test func rulesApplyInListOrder() {
        let out = TranscriptPostProcessor.applyingVocabulary(
            "a", rules: [rule("a", "b"), rule("b", "c")])
        #expect(out == "c")
    }

    @Test func disabledRulesAreSkipped() {
        let out = TranscriptPostProcessor.applyingVocabulary(
            "clod", rules: [rule("clod", "Claude", enabled: false)])
        #expect(out == "clod")
    }

    @Test func replacementContainingPhraseDoesNotLoop() {
        let out = TranscriptPostProcessor.applyingVocabulary(
            "api and api", rules: [rule("api", "API")])
        #expect(out == "API and API")
    }

    @Test func allOccurrencesReplaced() {
        let out = TranscriptPostProcessor.applyingVocabulary(
            "teh cat and teh dog", rules: [rule("teh", "the")])
        #expect(out == "the cat and the dog")
    }

    @Test func blankPhraseIgnored() {
        let out = TranscriptPostProcessor.applyingVocabulary(
            "text", rules: [rule("   ", "x")])
        #expect(out == "text")
    }

    @Test func regexMetacharactersInPhraseAreLiteral() {
        let out = TranscriptPostProcessor.applyingVocabulary(
            "c++ rocks", rules: [rule("c++", "C++")])
        #expect(out == "C++ rocks")
    }

    @Test func unicodePhrasesMatchWholeWords() {
        let out = TranscriptPostProcessor.applyingVocabulary(
            "meet at the café tomorrow", rules: [rule("café", "coffee shop")])
        #expect(out == "meet at the coffee shop tomorrow")
    }
}

struct VocabStoreTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "vocab-tests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    @Test func persistsAndReloads() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = VocabStore(defaults: defaults)
        let id = store.addRule()
        store.update(id, phrase: "clod", replacement: "Claude")

        let reloaded = VocabStore(defaults: defaults)
        #expect(reloaded.rules.count == 1)
        #expect(reloaded.rules.first?.phrase == "clod")
        #expect(reloaded.rules.first?.replacement == "Claude")
        #expect(reloaded.rules.first?.enabled == true)
    }

    @Test func deleteRemovesRule() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = VocabStore(defaults: defaults)
        let id = store.addRule()
        store.delete(id)
        #expect(store.rules.isEmpty)
    }

    @Test func updateTogglesEnabled() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = VocabStore(defaults: defaults)
        let id = store.addRule()
        store.update(id, enabled: false)
        #expect(store.rules.first?.enabled == false)
    }
}
