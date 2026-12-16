//
//  AppUpdater.swift
//  muesli
//
//  Sparkle auto-update. The feed URL and the public key are in
//  Config/muesli-Info.plist; docs/releasing.md describes the release side.
//

import AppKit
import Sparkle
import os

/// The decisions around updating that don't need Sparkle, so they can be tested.
enum UpdatePolicy {
    /// What `SUPublicEDKey` holds in the repository until the release key exists.
    static let publicKeyPlaceholder = "__SPARKLE_PUBLIC_KEY__"

    /// An ed25519 public key is 32 bytes, base64 encoded. Anything else (the
    /// placeholder, an empty or mangled value) means this build cannot verify
    /// an update, so the updater is not started at all.
    static func isUsablePublicKey(_ value: String?) -> Bool {
        guard let value, value != publicKeyPlaceholder,
              let data = Data(base64Encoded: value) else { return false }
        return data.count == 32
    }

    /// A feed is only accepted over https.
    static func isUsableFeed(_ value: String?) -> Bool {
        guard let value, let url = URL(string: value) else { return false }
        return url.scheme == "https" && !(url.host ?? "").isEmpty
    }

    /// Scheduled checks wait while a meeting is recorded: an update window must
    /// not come up in the middle of one. A check the user asks for always runs.
    static func mayCheck(userInitiated: Bool, meetingActive: Bool) -> Bool {
        userInitiated || !meetingActive
    }

    static func menuTitle(pendingVersion: String?) -> String {
        if let pendingVersion { "Install Update (\(pendingVersion))…" } else { "Check for Updates…" }
    }
}

@MainActor
final class AppUpdater: NSObject {
    private let log = Logger(subsystem: "studio.oio.muesli", category: "Update")
    private var controller: SPUStandardUpdaterController?
    private let meetingActive: () -> Bool
    /// Version of an update found by a scheduled check and not installed yet.
    private(set) var pendingVersion: String?

    /// Whether this build can update itself (false for Debug builds and for a
    /// build whose Info.plist still has the placeholder key).
    var isAvailable: Bool { controller != nil }
    var canCheckForUpdates: Bool { controller?.updater.canCheckForUpdates ?? false }
    var menuTitle: String { UpdatePolicy.menuTitle(pendingVersion: pendingVersion) }

    init(bundle: Bundle = .main, meetingActive: @escaping () -> Bool) {
        self.meetingActive = meetingActive
        super.init()
        #if DEBUG
        // A Debug build has version 1.0 (1): it would offer every release.
        log.info("updater off: Debug build")
        #else
        let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
        guard UpdatePolicy.isUsablePublicKey(key), UpdatePolicy.isUsableFeed(feed) else {
            log.error("updater off: SUPublicEDKey or SUFeedURL is not set in this build")
            return
        }
        let controller = SPUStandardUpdaterController(startingUpdater: false,
                                                      updaterDelegate: self,
                                                      userDriverDelegate: self)
        self.controller = controller
        controller.startUpdater()
        #endif
    }

    /// Menu action. With an update already found, this brings its window forward.
    func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }
}

extension AppUpdater: SPUUpdaterDelegate {
    nonisolated func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        let allowed = MainActor.assumeIsolated {
            UpdatePolicy.mayCheck(userInitiated: updateCheck == .updates, meetingActive: meetingActive())
        }
        if !allowed {
            throw NSError(domain: "studio.oio.muesli.update", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "A meeting is being recorded; muesli checks for updates afterwards."
            ])
        }
    }
}

/// muesli has no Dock icon, so an update window opened by a scheduled check can
/// end up behind other windows. Sparkle asks such apps to remind the user
/// themselves: the HUD says so once, and the menu item names the update.
extension AppUpdater: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool,
                                                               forUpdate update: SUAppcastItem,
                                                               state: SPUUserUpdateState) {
        let version = update.displayVersionString
        let userInitiated = state.userInitiated
        MainActor.assumeIsolated {
            guard !userInitiated else { return }
            pendingVersion = version
            HUD.shared.show("muesli \(version) is available: see Install Update in the menu", delay: 5)
        }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated { pendingVersion = nil }
    }
}
