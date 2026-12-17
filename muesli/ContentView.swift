//
//  ContentView.swift
//  muesli
//
//  The Settings window.
//

import SwiftUI
import AppKit

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var showingVocabEditor = false
    /// Edited locally and written to the Keychain on commit, so a
    /// half-typed key is never stored or sent.
    @State private var keyDraft = ""
    @State private var keyDraftLoaded = false
    @FocusState private var keyFocused: Bool

    var body: some View {
        @Bindable var gateway = model.gateway
        @Bindable var meeting = model.meeting
        @Bindable var appModel = model

        Form {
            Section("Gateway") {
                TextField("URL", text: $gateway.urlString, prompt: Text("https://…"))
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                SecureField("API key", text: $keyDraft, prompt: Text("your personal key"))
                    .textFieldStyle(.roundedBorder)
                    .focused($keyFocused)
                    .onSubmit { gateway.setAPIKey(keyDraft) }
                    .onChange(of: keyFocused) { _, focused in
                        if !focused, keyDraftLoaded { gateway.setAPIKey(keyDraft) }
                    }
                HStack(spacing: 8) {
                    Button("Test connection") {
                        gateway.setAPIKey(keyDraft)
                        Task { await model.testConnection() }
                    }
                    .disabled(gateway.status == .testing)
                    statusIndicator
                    Spacer()
                }
                if let problem = gateway.keySaveError {
                    Text(problem).font(.footnote).foregroundStyle(.orange)
                }
                Text("Meetings are transcribed by the oio gateway: audio is sent there in short chunks and nothing is stored on it. Your key is personal and is kept in the macOS Keychain.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Microphone") {
                Picker("Input", selection: inputDeviceBinding) {
                    Text(systemDefaultLabel).tag(String?.none)
                    Divider()
                    ForEach(model.audioDevices.inputs, id: \.uid) { dev in
                        Text(dev.name).tag(String?.some(dev.uid))
                    }
                    if let pinned = model.inputDeviceUID,
                       !model.audioDevices.inputs.contains(where: { $0.uid == pinned }) {
                        Text("Pinned device (not connected)").tag(String?.some(pinned))
                    }
                }
                Text("Force a specific input. Use this if your AirPods or external mic isn't picked up when set as the OS default.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Refresh devices") { model.audioDevices.refresh() }
            }

            Section("Meetings") {
                LabeledContent("Save to") {
                    HStack {
                        Text((meeting.folderPath as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.canCreateDirectories = true
                            if panel.runModal() == .OK, let url = panel.url {
                                meeting.folderPath = url.path
                            }
                        }
                    }
                }
                Toggle("Keep audio recording (.m4a)", isOn: $meeting.keepAudio)
                Toggle("Refine transcript with Nemotron after the meeting", isOn: $meeting.refineWithNemotron)
                    .help("After the meeting is saved, the recording is transcribed again with NVIDIA Nemotron 3.5 Transcribe on the oio server (a few minutes per hour of audio). Nothing is downloaded to this Mac. If it fails, the live transcript is kept.")
                Toggle("Add a recap at the top of the transcript", isOn: $meeting.recapEnabled)
                    .help("When the transcript is final, a language model on the oio server reads it and writes a recap: a summary, the topics, the decisions, the open questions and who does what. It appears at the top of the transcript a few minutes later. If it fails, the transcript stays as it is.")
                Text("Each meeting gets its own folder here, with the transcript, the audio and the screenshots. They stay on your Mac. If part of a meeting could not be transcribed, its audio is kept even with this off.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Screenshots") {
                LabeledContent("Hotkey") {
                    ShortcutRecorder(shortcut: $appModel.screenshotShortcut)
                }
                if let problem = model.hotKeyError {
                    Text(problem).font(.footnote).foregroundStyle(.orange)
                }
                Text("During a meeting, the hotkey (or the menu item) saves a screenshot of the display under the mouse and adds it to the transcript at that moment. It needs the Screen Recording permission. Screenshots stay in the meeting\u{2019}s folder on your Mac.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Vocabulary") {
                LabeledContent("Rules") {
                    Text("\(model.vocab.rules.count)")
                        .foregroundStyle(.secondary)
                }
                Button("Edit vocabulary…") { showingVocabEditor = true }
                Text("Fix words the transcriber hears wrong (names, product words). Applied to every transcript line.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, minHeight: 480)
        .sheet(isPresented: $showingVocabEditor) {
            VocabularyEditor(store: model.vocab)
        }
        .onAppear {
            if !keyDraftLoaded {
                keyDraft = model.gateway.apiKey
                keyDraftLoaded = true
            }
        }
        .onDisappear { if keyDraftLoaded { model.gateway.setAPIKey(keyDraft) } }
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch model.gateway.status {
        case .unknown:
            if let problem = model.gateway.configurationProblem {
                Text(problem).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            }
        case .testing:
            ProgressView().controlSize(.small)
        case .ok(let upstream):
            if upstream == "up" {
                Label("connected", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Label("key accepted · transcription server \(upstream)",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
        case .failed(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }

    private var inputDeviceBinding: Binding<String?> {
        Binding(
            get: { model.inputDeviceUID },
            set: { model.inputDeviceUID = $0 }
        )
    }

    private var systemDefaultLabel: String {
        let name = model.audioDevices.defaultUID.flatMap { uid in
            model.audioDevices.inputs.first(where: { $0.uid == uid })?.name
        }
        return name.map { "System default (\($0))" } ?? "System default"
    }
}
