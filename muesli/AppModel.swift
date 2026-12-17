//
//  AppModel.swift
//  muesli
//
//  The app's one model object: settings stores, the gateway client and the
//  meeting session, wired together. Views get it from the environment.
//

import Foundation
import Observation
import os

@MainActor
@Observable
final class AppModel {
    private let log = Logger(subsystem: "studio.oio.muesli", category: "App")

    let audioDevices = AudioDevicesObserver()
    let vocab = VocabStore()
    let gateway = GatewaySettings()
    @ObservationIgnored let client = GatewayClient()
    /// The shared project list the start prompt completes from.
    @ObservationIgnored let projects = ProjectStore()
    /// `@ObservationIgnored` keeps the @Observable macro from rewriting the
    /// accessor, which is incompatible with `lazy`.
    @ObservationIgnored
    private(set) lazy var meeting = MeetingSession(
        client: client,
        gateway: gateway,
        vocab: vocab,
        selectedInputUID: { [unowned self] in inputDeviceUID }
    )

    @ObservationIgnored private let shortcutStore = ScreenshotShortcutStore()
    @ObservationIgnored private var hotKey: HotKeyManager?

    /// The screenshot hotkey. Changing it saves it and re-registers.
    var screenshotShortcut: ScreenshotShortcut = ScreenshotShortcutStore().load() {
        didSet {
            shortcutStore.save(screenshotShortcut)
            registerHotKey()
        }
    }
    /// Why the hotkey is not active (taken by another app), for Settings.
    private(set) var hotKeyError: String?

    private static let inputDeviceUIDKey = "inputDeviceUID"

    /// nil = follow the system default. Otherwise a stable
    /// `kAudioDevicePropertyDeviceUID` for the device the user pinned.
    var inputDeviceUID: String? = UserDefaults.standard.string(forKey: AppModel.inputDeviceUIDKey) {
        didSet {
            if let uid = inputDeviceUID {
                UserDefaults.standard.set(uid, forKey: AppModel.inputDeviceUIDKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AppModel.inputDeviceUIDKey)
            }
        }
    }

    init() {
        gateway.onChange = { [unowned self] in meeting.gatewaySettingsChanged() }
    }

    /// Create the global hotkey (called once at launch, not in unit tests).
    func startHotKey() {
        hotKey = HotKeyManager { [unowned self] in
            Task { await meeting.takeScreenshot() }
        }
        registerHotKey()
    }

    private func registerHotKey() {
        hotKeyError = hotKey?.register(screenshotShortcut)
    }

    func takeScreenshot() {
        Task { await meeting.takeScreenshot() }
    }

    /// Launch work: say whether the gateway is set up, and fetch the speaker
    /// model in the background so the first meeting does not wait for it.
    /// `updatedTo`: this is the first launch after an update to that version.
    func warmUp(updatedTo: String? = nil) async {
        if let updatedTo {
            HUD.shared.show(UpdatePolicy.updatedMessage, preview: "now version \(updatedTo)", delay: 5)
        } else {
            HUD.shared.show(gateway.isConfigured
                            ? "muesli ready"
                            : "muesli · set the gateway in Settings", delay: 2.5)
        }
        do {
            try await meeting.diarization.load()
            log.info("Speaker model loaded")
        } catch {
            log.error("Speaker model load failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func testConnection() async {
        await gateway.testConnection(using: client)
    }
}
