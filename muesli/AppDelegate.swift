//
//  AppDelegate.swift
//  muesli
//

import AppKit
import CoreServices
import SwiftUI
import os

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    static weak var shared: AppDelegate?

    private let log = Logger(subsystem: "studio.oio.muesli", category: "App")
    private(set) var model: AppModel!
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var loginItem: NSMenuItem?
    private var updater: AppUpdater!
    /// Keeps a meeting start and an update's relaunch apart.
    private let relaunchGate = RelaunchGate()
    private let updateItem = NSMenuItem(title: "Check for Updates…",
                                        action: #selector(checkForUpdates), keyEquivalent: "")
    private var terminationPending = false
    /// Quit was chosen in muesli's menu.
    private var quitChosen = false
    /// An update's quit found muesli busy and was cancelled: muesli quits by
    /// itself when it is idle.
    private var quitWhenIdle = false
    private let meetingItem = NSMenuItem(title: "Start Meeting Recording",
                                         action: #selector(toggleMeeting), keyEquivalent: "")
    /// Visible only while a meeting is recording with its HUD minimized.
    private let showMeetingHUDItem = NSMenuItem(title: "Show Meeting HUD",
                                                action: #selector(showMeetingHUD), keyEquivalent: "")

    private let screenshotItem = NSMenuItem(title: "Take Screenshot",
                                            action: #selector(takeScreenshot), keyEquivalent: "")

    func applicationDidFinishLaunching(_ note: Notification) {
        // Unit-test run: the test bundle injects into this app as TEST_HOST.
        // Don't spin up the HUD or any model — tests only need the module loaded.
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil {
            return
        }

        AppDelegate.shared = self

        model = AppModel()
        model.startHotKey()
        // First launch of a newer version (an update was installed): say so once.
        // Not in Debug: its version is always 1.0 and it shares the defaults.
        var updatedTo: String?
        #if !DEBUG
        updatedTo = UpdatePolicy.noteLaunch(
            current: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            defaults: .standard)
        #endif
        Task { await model.warmUp(updatedTo: updatedTo) }
        updater = AppUpdater(gate: relaunchGate, blocker: { [weak self] in self?.updateBlocker })

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        refreshStatusIcon()
        model.meeting.onStateChange = { [weak self] in self?.refreshStatusIcon() }
        statusItem.menu = buildMenu()
    }

    private func buildMenu() -> NSMenu {
        let m = NSMenu()
        meetingItem.target = self
        m.addItem(meetingItem)
        showMeetingHUDItem.isHidden = true
        m.addItem(showMeetingHUDItem)
        screenshotItem.target = self
        m.addItem(screenshotItem)
        m.addItem(withTitle: "System Audio Privacy…",
                  action: #selector(openSystemAudioPrivacy), keyEquivalent: "")
        m.addItem(.separator())
        m.addItem(withTitle: "Settings…",            action: #selector(openSettings), keyEquivalent: ",")
        m.addItem(.separator())
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.state = LoginItem.isEnabled ? .on : .off
        m.addItem(login)
        loginItem = login
        m.addItem(updateItem)
        m.addItem(.separator())
        m.addItem(withTitle: "Quit muesli",          action: #selector(quit),         keyEquivalent: "q")
        for item in m.items where item.action != nil { item.target = self }
        m.delegate = self
        return m
    }

    /// The menu auto-enables items, so a plain `isEnabled = false` doesn't
    /// stick — disabled states have to be answered here.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleMeeting): model.meeting.state != .finalizing
        case #selector(takeScreenshot):
            if case .recording = model.meeting.state { true } else { false }
        case #selector(checkForUpdates): updater.canCheckForUpdates
        default: true
        }
    }

    @objc private func toggleMeeting() {
        let meeting = model.meeting
        if meeting.isActive {
            MeetingStartPrompt.shared.dismiss()
            Task { await meeting.stop() }
        } else if !model.gateway.isConfigured {
            // Nothing can be transcribed without the gateway: say so and
            // open Settings instead of recording into a wall of failures.
            HUD.shared.show(GatewayError.notConfigured.userMessage, delay: 3)
            openSettings()
        } else if relaunchGate.relaunchApproved {
            // The app is about to quit for an update: a meeting started now
            // would be cut off.
            HUD.shared.show(UpdatePolicy.updatingMessage, delay: 3)
        } else {
            // Ask for optional context first ("Interview with Alex") — it
            // titles the transcript — and an optional project from the
            // shared list. The list is refreshed in the background; neither
            // that nor adding a new name holds the recording up.
            let model = model!
            let gate = relaunchGate
            model.projects.refresh(client: model.client, config: model.gateway.config)
            MeetingStartPrompt.shared.show(projects: { model.projects.suggestions }) { context, typed in
                // Reserved here, in the same turn of the main actor as the
                // Return key: the prompt is gone and the session does not
                // say "starting" yet, and an update must not slip in between.
                guard gate.reserveStart() else {
                    HUD.shared.show(UpdatePolicy.updatingMessage, delay: 3)
                    return
                }
                let project = model.projects.use(typed, client: model.client,
                                                 config: model.gateway.config)
                Task {
                    await meeting.start(context: context, project: project)
                    gate.releaseStart()
                }
            }
        }
    }

    @objc private func takeScreenshot() { model.takeScreenshot() }

    @objc private func checkForUpdates() { updater.checkForUpdates() }

    /// What a relaunch for an update would interrupt right now, if anything.
    private var updateBlocker: UpdateBlocker? {
        guard let model else { return nil }
        return UpdatePolicy.blocker(meetingActive: model.meeting.isActive,
                                    startPromptOpen: MeetingStartPrompt.shared.isShowing,
                                    startReserved: relaunchGate.startReserved,
                                    refining: model.meeting.isRefining,
                                    recapping: model.meeting.isRecapping,
                                    settingsInUse: settingsWindow?.isKeyWindow == true)
    }

    @objc private func showMeetingHUD() {
        // The meeting drive tick (~250 ms) re-shows the HUD once un-minimized.
        model.meeting.hudMinimized = false
    }

    private func refreshStatusIcon() {
        statusItem.button?.image = StatusIcon.image(recording: model.meeting.isActive)
    }

    @objc private func toggleLaunchAtLogin() {
        let enabled = LoginItem.toggle()
        loginItem?.state = enabled ? .on : .off
    }

    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            do {
                // Main status-bar menu about to open: reflect the live login state
                // (the user may have toggled it in System Settings since launch).
                self.loginItem?.state = LoginItem.isEnabled ? .on : .off
                self.updateItem.title = self.updater.menuTitle
                switch self.model.meeting.state {
                case .idle:
                    self.meetingItem.title = "Start Meeting Recording"
                case .recording:
                    let seconds = Int(self.model.meeting.elapsed)
                    self.meetingItem.title = String(format: "Stop Meeting (%02d:%02d)",
                                                    seconds / 60, seconds % 60)
                case .finalizing:
                    self.meetingItem.title = "Finalizing Meeting…"
                }
                self.screenshotItem.title = "Take Screenshot (\(self.model.screenshotShortcut.displayString))"
                self.meetingItem.isEnabled = self.model.meeting.state != .finalizing
                var hudHidden = false
                if case .recording = self.model.meeting.state {
                    hudHidden = self.model.meeting.hudMinimized
                }
                self.showMeetingHUDItem.isHidden = !hudHidden
            }
        }
    }

    @objc func openSettings() {
        if let w = settingsWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = ContentView().environment(model)
        let vc = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: vc)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.title = "muesli"
        w.center()
        w.isReleasedWhenClosed = false
        w.delegate = SettingsWindowDelegate.shared
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = w
    }

    @objc private func openSystemAudioPrivacy() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Busy in the sense of an update: anything a relaunch would interrupt
    /// other than an open Settings window.
    private var busyForUpdate: Bool {
        updateBlocker.map { $0 != .windowOpen } ?? false
    }

    /// The quit event that is being handled comes with a logout, restart or
    /// shutdown (those carry a reason; a plain quit request does not).
    private var quitIsSystemShutdown: Bool {
        let reason = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        return (reason?.enumCodeValue ?? 0) != 0
    }

    /// An update's quit arrived while muesli is busy (it can be late: Sparkle
    /// asks through its installer, some time after the relaunch was let go).
    /// Nothing is cut off: the quit was cancelled, the installer keeps
    /// waiting for muesli to quit, and muesli does so when it is idle.
    private func quitForUpdateWhenIdle() {
        guard !quitWhenIdle else { return }
        quitWhenIdle = true
        log.info("update: quit request while busy; muesli quits when it is idle")
        Task {
            while busyForUpdate {
                try? await Task.sleep(for: .seconds(2))
            }
            // Same turn of the main actor as the check: nothing can start
            // in between.
            quitWhenIdle = false
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model != nil else { return .terminateNow }
        if relaunchGate.terminationAnswer(busy: busyForUpdate, askedByPerson: quitChosen,
                                          systemShutdown: quitIsSystemShutdown) == .whenIdle {
            quitForUpdateWhenIdle()
            return .terminateCancel
        }
        guard model.meeting.isActive || model.meeting.isRefining || model.meeting.isRecapping
        else { return .terminateNow }
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        Task {
            while model.meeting.isActive {
                if case .recording = model.meeting.state {
                    await model.meeting.stop()
                } else {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            // A refinement or a recap in flight is given up (its job is
            // cancelled on the gateway); the meeting's saved transcript stays.
            await model.meeting.abandonRefinements()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func clearSettingsWindow() {
        // End editing first so a key typed but not submitted is saved.
        settingsWindow?.makeFirstResponder(nil)
        settingsWindow = nil
    }

    @objc func quit() {
        quitChosen = true
        NSApp.terminate(nil)
    }
}

@MainActor
final class SettingsWindowDelegate: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowDelegate()
    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor in AppDelegate.shared?.clearSettingsWindow() }
    }
}
