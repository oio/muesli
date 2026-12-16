//
//  TranscriptPostProcessor.swift
//  muesli
//

import Foundation

/// Text cleanup applied to what the gateway transcribed. Pure functions — unit-tested.
enum TranscriptPostProcessor {
    /// Apply vocabulary rules in list order: literal phrase → replacement,
    /// whole-word (\b anchored), case-insensitive. Each rule runs one full
    /// pass over the current text; replacements are never re-scanned by the
    /// same rule, so "api → API" can't loop.
    static func applyingVocabulary(_ text: String, rules: [VocabRule]) -> String {
        var out = text
        for rule in rules where rule.enabled {
            let phrase = rule.phrase.trimmingCharacters(in: .whitespaces)
            guard !phrase.isEmpty else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: phrase)
            let leading = phrase.first.map { $0.isLetter || $0.isNumber || $0 == "_" } == true ? "\\b" : ""
            let trailing = phrase.last.map { $0.isLetter || $0.isNumber || $0 == "_" } == true ? "\\b" : ""
            let pattern = leading + escaped + trailing
            guard let regex = try? NSRegularExpression(pattern: pattern,
                                                       options: [.caseInsensitive]) else { continue }
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(
                in: out, range: range,
                withTemplate: NSRegularExpression.escapedTemplate(for: rule.replacement))
        }
        return out
    }

    /// Common backchannels a meeting transcript should keep even when they
    /// are a lone sub-0.4 s word.
    private static let backchannels: Set<String> = [
        "yeah", "yes", "yep", "no", "nope", "okay", "ok", "cool", "right",
        "sure", "mm-hmm", "mm", "mhm", "uh-huh", "hi", "hello", "hey", "bye",
        "ciao", "thanks", "wow", "oh", "ah", "so", "and", "but", "well", "hmm",
    ]

    /// Meeting-transcript noise filter. Parakeet v3 is multilingual and
    /// confidently transcribes coughs, laughs, and mumbles as short
    /// foreign-language fragments ("Мультский.", "- Nie."). Two conservative
    /// rules, tuned to never drop normal backchannels ("Yeah.", "Okay."):
    /// 1. A fragment of ≤3 words whose letters are mostly non-Latin script —
    ///    a real switch to another script produces whole sentences, not
    ///    isolated words.
    /// 2. A single word crammed under 0.4 s that isn't a known backchannel.
    static func isLikelyHallucination(_ text: String, duration: Double) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let words = trimmed.split(whereSeparator: { $0.isWhitespace })
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return true }   // punctuation-only

        if words.count <= 3 {
            let letters = trimmed.unicodeScalars.filter { CharacterSet.letters.contains($0) }
            let latin = letters.filter { $0.value < 0x250 || (0x1E00..<0x1F00).contains($0.value) }
            if !letters.isEmpty, latin.count * 2 < letters.count { return true }
        }
        if words.count == 1, duration < 0.4, !backchannels.contains(words[0].lowercased()) {
            return true
        }
        return false
    }
}
