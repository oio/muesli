//
//  VocabStore.swift
//  muesli
//

import Foundation
import Observation

/// One literal replacement applied to transcribed speech: whole-word,
/// case-insensitive, in list order. Fixes words the STT model reliably gets
/// wrong ("clod" → "Claude").
struct VocabRule: Identifiable, Codable, Hashable {
    var id: UUID
    var phrase: String
    var replacement: String
    var enabled: Bool

    init(id: UUID = UUID(), phrase: String = "", replacement: String = "", enabled: Bool = true) {
        self.id = id
        self.phrase = phrase
        self.replacement = replacement
        self.enabled = enabled
    }

    // Tolerant decode so adding a field later doesn't invalidate stored JSON
    // (synthesized Codable throws on missing keys — would nuke user rules).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        phrase = try c.decodeIfPresent(String.self, forKey: .phrase) ?? ""
        replacement = try c.decodeIfPresent(String.self, forKey: .replacement) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

@Observable
final class VocabStore {
    private static let rulesKey = "vocabRules"
    private let defaults: UserDefaults

    private(set) var rules: [VocabRule] {
        didSet { persist() }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.rules = (defaults.data(forKey: Self.rulesKey)
            .flatMap { try? JSONDecoder().decode([VocabRule].self, from: $0) }) ?? []
    }

    @discardableResult
    func addRule() -> UUID {
        let rule = VocabRule()
        rules.append(rule)
        return rule.id
    }

    func update(_ id: UUID, phrase: String? = nil, replacement: String? = nil, enabled: Bool? = nil) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        if let phrase { rules[index].phrase = phrase }
        if let replacement { rules[index].replacement = replacement }
        if let enabled { rules[index].enabled = enabled }
    }

    func delete(_ id: UUID) {
        rules.removeAll { $0.id == id }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Self.rulesKey)
        }
    }
}
