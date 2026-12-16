//
//  VocabularyEditor.swift
//  muesli
//

import SwiftUI

struct VocabularyEditor: View {
    @Bindable var store: VocabStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            if store.rules.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "character.book.closed")
                        .font(.system(size: 32))
                        .foregroundStyle(.tertiary)
                    Text("No vocabulary rules")
                        .foregroundStyle(.secondary)
                    Text("Click + to add one. Rules fix words the transcriber hears wrong, e.g. \u{201C}clod\u{201D} → \u{201C}Claude\u{201D}.")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(store.rules) { rule in
                            ruleRow(rule)
                        }
                    }
                    .padding(12)
                }
            }

            Divider()
            HStack {
                Button {
                    store.addRule()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("Add rule")
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 520, minHeight: 340)
    }

    private func ruleRow(_ rule: VocabRule) -> some View {
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(
                get: { rule.enabled },
                set: { store.update(rule.id, enabled: $0) }
            ))
            .labelsHidden()
            .help("Enable rule")

            TextField("heard", text: Binding(
                get: { rule.phrase },
                set: { store.update(rule.id, phrase: $0) }
            ))
            .textFieldStyle(.roundedBorder)

            Image(systemName: "arrow.right")
                .foregroundStyle(.secondary)

            TextField("replace with", text: Binding(
                get: { rule.replacement },
                set: { store.update(rule.id, replacement: $0) }
            ))
            .textFieldStyle(.roundedBorder)

            Button {
                store.delete(rule.id)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Delete rule")
        }
    }
}
