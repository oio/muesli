//
//  AppUpdater.swift
//  muesli
//
//  Sparkle auto-update. The feed URL and the public key are in
//  Config/muesli-Info.plist; docs/releasing.md describes the release side.
//

import AppKit
import CoreServices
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

    /// `readyVersion`: an update that is downloaded and waits for muesli to be
    /// idle. `pendingVersion`: one that Sparkle's own window offers (the
    /// fallback when an update cannot be installed silently).
    static func menuTitle(readyVersion: String? = nil, pendingVersion: String?) -> String {
        if let readyVersion {
            "Restart to Update (\(readyVersion))"
        } else if let pendingVersion {
            "Install Update (\(pendingVersion))…"
        } else {
            "Check for Updates…"
        }
    }

    /// What a relaunch for an update would interrupt right now, if anything.
    /// The start prompt and a start that was just committed count as the
    /// meeting itself: nothing may relaunch the app under them, not even
    /// "Restart to Update". Settings counts only while someone is in it (a
    /// window left open in the background must not hold updates back for
    /// days), and not at all for a restart the person asked for.
    static func blocker(meetingActive: Bool, startPromptOpen: Bool, startReserved: Bool,
                        refining: Bool, recapping: Bool, settingsInUse: Bool) -> UpdateBlocker? {
        if meetingActive || startPromptOpen || startReserved { return .meeting }
        if refining { return .refining }
        if recapping { return .recapping }
        if settingsInUse { return .windowOpen }
        return nil
    }

    /// Why the system asks apps to quit: log out, restart and shut down, each
    /// with and without its confirmation dialog (`AERegistry.h`).
    static let systemQuitReasons: Set<OSType> = [
        OSType(kAELogOut), OSType(kAEReallyLogOut), OSType(kAEShowRestartDialog), OSType(kAERestart),
        OSType(kAEShowShutdownDialog), OSType(kAEShutDown),
    ]

    /// Whether a quit event comes with a logout, restart or shutdown. Such
    /// an event carries `kAEQuitReason`; the SDK documents it as a
    /// parameter, and it is looked for as an attribute too. A plain quit
    /// request (Sparkle's installer, AppleScript) has none.
    static func isSystemShutdown(quitEvent: NSAppleEventDescriptor?) -> Bool {
        guard let quitEvent else { return false }
        let keyword = AEKeyword(kAEQuitReason)
        let reasons = [quitEvent.paramDescriptor(forKeyword: keyword),
                       quitEvent.attributeDescriptor(forKeyword: keyword)]
        return reasons.contains { reason in
            guard let reason else { return false }
            return systemQuitReasons.contains(reason.enumCodeValue)
                || systemQuitReasons.contains(reason.typeCodeValue)
        }
    }

    /// What Start says while the app is about to relaunch for an update.
    static let updatingMessage = "updating muesli…"

    static let lastLaunchedVersionKey = "lastLaunchedVersion"
    static let updatedMessage = "muesli has been updated!"

    /// The version to announce after a launch, or nil when there is nothing to
    /// say: the first launch ever, the same version as last time, or an older
    /// one (someone put an earlier build back). `ranBefore` covers a copy from
    /// before muesli remembered its version: it has run, so this is an update.
    static func updatedVersion(last: String?, current: String, ranBefore: Bool = false) -> String? {
        guard !current.isEmpty else { return nil }
        guard let last else { return ranBefore ? current : nil }
        return last.compare(current, options: .numeric) == .orderedAscending ? current : nil
    }

    /// Call once per launch: remembers `current` and returns the version to
    /// announce, if this launch is the first one of a newer version.
    static func noteLaunch(current: String?, defaults: UserDefaults) -> String? {
        guard let current, !current.isEmpty else { return nil }
        let last = defaults.string(forKey: lastLaunchedVersionKey)
        // Sparkle writes this key on its first check, so it is there on any
        // copy that has run before and absent on a first launch.
        let ranBefore = defaults.object(forKey: "SULastCheckTime") != nil
        defaults.set(current, forKey: lastLaunchedVersionKey)
        return updatedVersion(last: last, current: current, ranBefore: ranBefore)
    }
}

/// Why a downloaded update cannot be installed right now. Installing relaunches
/// the app, so it waits for all of these.
enum UpdateBlocker: Equatable {
    /// A meeting is starting, recording or being finalized, or the start
    /// prompt is open.
    case meeting
    /// A finished meeting is being transcribed again; a relaunch would give
    /// that up (the job is not picked up again after a restart).
    case refining
    /// The recap of a finished meeting is being made; a relaunch would give
    /// that up too.
    case recapping
    /// Someone is typing in Settings.
    case windowOpen

    func waitMessage(version: String) -> String {
        switch self {
        case .meeting: "muesli \(version) installs after the meeting"
        case .refining: "muesli \(version) installs after the refinement"
        case .recapping: "muesli \(version) installs after the recap"
        case .windowOpen: "muesli \(version) installs when its window is closed"
        }
    }
}

/// Starting a meeting and relaunching for an update exclude each other. Both
/// sides ask here, on the main actor, so there is no moment in which both
/// can go ahead: a start is reserved the instant the prompt is committed
/// (before the session has had a chance to say it is starting) and holds a
/// relaunch back; a relaunch that was approved refuses every start until the
/// app has quit or the install has failed.
///
/// Sparkle asks the app to quit some time after the approval, through its
/// installer (an Apple quit event, which the app may cancel; the installer
/// then waits, without a time limit, until the app has quit). It does not
/// always say when an install came to nothing. So refusing starts has a
/// limit, `approvalLifetime` on a monotonic clock: one stuck install must
/// not refuse every meeting until someone quits muesli by hand.
///
/// That limit is a courtesy, not the safety. What keeps a meeting from
/// being cut off, whenever the quit arrives, is `terminationAnswer`: once a
/// relaunch was approved in this run, a quit that nobody at this Mac chose
/// and that finds muesli busy is cancelled, and the app quits by itself
/// when it is idle (the installer is still waiting and relaunches it).
@MainActor
final class RelaunchGate {
    static let approvalLifetime: TimeInterval = 120

    enum TerminationAnswer: Equatable {
        /// Go on as for any quit (a meeting is stopped and saved first).
        case proceed
        /// Cancel this quit; quit when muesli is idle.
        case whenIdle
    }

    /// Seconds on a clock that only goes forward (the system's uptime).
    private let now: () -> TimeInterval
    private var startsReserved = 0
    private var approvedAt: TimeInterval?
    /// A relaunch was approved at some point in this run. Never cleared: a
    /// quit request of Sparkle's installer can still be on its way after
    /// the approval ran out or was called off.
    private(set) var relaunchEverApproved = false

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// A start was committed and has not finished starting (or failing).
    var startReserved: Bool { startsReserved > 0 }

    /// The app is about to be asked to quit for an update.
    var relaunchApproved: Bool {
        guard let approvedAt else { return false }
        return now() - approvedAt < Self.approvalLifetime
    }

    /// Call synchronously when the person commits the start. False when the
    /// app is about to relaunch: the start must not happen.
    func reserveStart() -> Bool {
        guard !relaunchApproved else { return false }
        startsReserved += 1
        return true
    }

    /// The start is over: the meeting is recording (the session says so
    /// itself from here on) or it could not start.
    func releaseStart() {
        startsReserved = max(0, startsReserved - 1)
    }

    /// The updater's last word before it lets Sparkle go on. False while a
    /// start is reserved: the relaunch has to wait.
    @discardableResult
    func approveRelaunch() -> Bool {
        guard !startReserved else { return false }
        approvedAt = now()
        relaunchEverApproved = true
        return true
    }

    /// The app is asked to quit. `busy`: a meeting is starting, recording or
    /// being finalized, the start prompt is open, or a refinement or recap
    /// is running. `askedByPerson`: Quit in muesli's menu. `systemShutdown`:
    /// the quit comes with a logout, restart or shutdown. Those two go on
    /// as always. Any other quit after an approved relaunch is the update's
    /// (or cannot be told from it) and must not cut anything off, however
    /// late it arrives.
    func terminationAnswer(busy: Bool, askedByPerson: Bool, systemShutdown: Bool) -> TerminationAnswer {
        busy && relaunchEverApproved && !askedByPerson && !systemShutdown ? .whenIdle : .proceed
    }

    /// The install failed or was postponed after all: starts are fine again.
    func relaunchCalledOff() {
        approvedAt = nil
    }
}

/// What `applicationShouldTerminate` does with a quit request that may be an
/// update's: cancel it while muesli is busy, and quit once it is idle. No
/// AppKit calls in here (busy, quit and the wait are closures), so it can be
/// tested.
@MainActor
final class UpdateQuitDeferral {
    private let gate: RelaunchGate
    private let busy: () -> Bool
    private let quit: () -> Void
    private let wait: () async -> Void
    /// The wait for idle, while one is running.
    private(set) var waiting: Task<Void, Never>?

    init(gate: RelaunchGate, busy: @escaping () -> Bool, quit: @escaping () -> Void,
         wait: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(2)) }) {
        self.gate = gate
        self.busy = busy
        self.quit = quit
        self.wait = wait
    }

    /// True: cancel this termination; muesli quits by itself when it is
    /// idle (one wait, however many requests arrive). False: go on as for
    /// any quit.
    func shouldCancel(askedByPerson: Bool, quitEvent: NSAppleEventDescriptor?) -> Bool {
        let answer = gate.terminationAnswer(busy: busy(), askedByPerson: askedByPerson,
                                            systemShutdown: UpdatePolicy.isSystemShutdown(quitEvent: quitEvent))
        guard answer == .whenIdle else { return false }
        if waiting == nil {
            waiting = Task {
                while busy() { await wait() }
                // Same turn of the main actor as the check: nothing can
                // start in between.
                waiting = nil
                quit()
            }
        }
        return true
    }
}

/// Holds a downloaded update until muesli is idle. No Sparkle in here: the
/// install is a closure, so the waiting can be tested.
@MainActor
final class DeferredInstall {
    enum Outcome: Equatable {
        case nothingPending
        case started
        case waiting
        case blocked(UpdateBlocker)
    }

    /// A scheduled install needs this many idle polls in a row, so it does not
    /// slip into the moment between two states (a meeting about to start, a
    /// refinement about to be queued) or cover the "meeting saved" note.
    static let idlePollsNeeded = 2

    private let externalBlocker: () -> UpdateBlocker?
    private let gate: RelaunchGate
    private var install: (() -> Void)?
    private var idlePolls = 0
    private(set) var version: String?

    var isPending: Bool { install != nil }

    init(blocker: @escaping () -> UpdateBlocker?, gate: RelaunchGate) {
        self.externalBlocker = blocker
        self.gate = gate
    }

    /// A start that is reserved is a meeting, whatever the app says.
    private func blocker() -> UpdateBlocker? {
        gate.startReserved ? .meeting : externalBlocker()
    }

    func hold(version: String, install: @escaping () -> Void) {
        self.version = version
        self.install = install
        idlePolls = 0
    }

    /// The timer's question: is it time? Runs the install after enough idle
    /// polls in a row; anything in the way starts the count again.
    @discardableResult
    func poll() -> Outcome {
        guard install != nil else { return .nothingPending }
        if let blocker = blocker() {
            idlePolls = 0
            return .blocked(blocker)
        }
        idlePolls += 1
        guard idlePolls >= Self.idlePollsNeeded else { return .waiting }
        return start()
    }

    /// The person chose "Restart to Update": no waiting for idle polls, and an
    /// open window does not count (they asked). A meeting, a refinement or a
    /// recap still does.
    @discardableResult
    func installNow() -> Outcome {
        guard install != nil else { return .nothingPending }
        if let blocker = blocker(), blocker != .windowOpen { return .blocked(blocker) }
        return start()
    }

    /// Running the install is the approval: Sparkle does not ask again when
    /// it resumes an install it had postponed, and it asks the app to quit
    /// only later. From here on no meeting can start.
    private func start() -> Outcome {
        guard gate.approveRelaunch() else { return .blocked(.meeting) }
        let run = install
        install = nil
        version = nil
        idlePolls = 0
        run?()
        return .started
    }
}

@MainActor
final class AppUpdater: NSObject {
    private static let silentUpdatesKey = "silentUpdatesSwitchedOn"
    private static let pollInterval: TimeInterval = 5

    private let log = Logger(subsystem: "studio.oio.muesli", category: "Update")
    private var controller: SPUStandardUpdaterController?
    private let blocker: () -> UpdateBlocker?
    private let gate: RelaunchGate
    private let deferred: DeferredInstall
    private var pollTimer: Timer?
    /// Version of an update that Sparkle's own window offers and that is not
    /// installed yet (only when an update cannot be installed silently).
    private(set) var pendingVersion: String?

    /// Whether this build can update itself (false for Debug builds and for a
    /// build whose Info.plist still has the placeholder key).
    var isAvailable: Bool { controller != nil }
    /// Whether the menu item does anything right now.
    var canCheckForUpdates: Bool {
        deferred.isPending || (controller?.updater.canCheckForUpdates ?? false)
    }
    var menuTitle: String {
        UpdatePolicy.menuTitle(readyVersion: deferred.version, pendingVersion: pendingVersion)
    }

    init(bundle: Bundle = .main, gate: RelaunchGate, blocker: @escaping () -> UpdateBlocker?) {
        self.blocker = blocker
        self.gate = gate
        self.deferred = DeferredInstall(blocker: blocker, gate: gate)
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
        // Sparkle reads SUAutomaticallyUpdate from the user defaults before the
        // Info.plist, and a copy that installed an update through Sparkle's
        // window may have "no" stored there. Switch it on once; a later choice
        // made in that window is kept.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: Self.silentUpdatesKey) {
            controller.updater.automaticallyDownloadsUpdates = true
            defaults.set(true, forKey: Self.silentUpdatesKey)
        }
        controller.startUpdater()
        #endif
    }

    /// Menu action. A downloaded update is installed (unless a meeting or a
    /// refinement is in the way); otherwise this checks, or brings the window
    /// of an update Sparkle already offers forward.
    func checkForUpdates() {
        let version = deferred.version ?? ""
        switch deferred.installNow() {
        case .started:
            stopPolling()
            log.info("installing \(version, privacy: .public): chosen in the menu")
            HUD.shared.show(UpdatePolicy.updatingMessage, delay: 5)
        case .blocked(let blocker):
            HUD.shared.show(blocker.waitMessage(version: version), delay: 4)
        case .waiting, .nothingPending:
            NSApp.activate(ignoringOtherApps: true)
            controller?.checkForUpdates(nil)
        }
    }

    /// Keeps `install` until muesli is idle and asks every few seconds.
    private func hold(version: String, install: @escaping () -> Void) {
        deferred.hold(version: version, install: install)
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollDeferred() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func pollDeferred() {
        let version = deferred.version ?? ""
        switch deferred.poll() {
        case .started:
            stopPolling()
            log.info("installing \(version, privacy: .public): muesli is idle")
        case .nothingPending:
            stopPolling()
        case .waiting, .blocked:
            break
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }
}

extension AppUpdater: SPUUpdaterDelegate {
    nonisolated func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        let allowed = MainActor.assumeIsolated {
            UpdatePolicy.mayCheck(userInitiated: updateCheck == .updates, meetingActive: blocker() == .meeting)
        }
        if !allowed {
            throw NSError(domain: "studio.oio.muesli.update", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "A meeting is being recorded; muesli checks for updates afterwards."
            ])
        }
    }

    /// An update was downloaded in the background and would be installed when
    /// muesli quits, which a menu-bar app rarely does. Returning true hands the
    /// install to us: it runs as soon as muesli is idle, without a window, and
    /// the app relaunches. Sparkle still installs it if muesli quits first.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        nonisolated(unsafe) let install = immediateInstallHandler
        MainActor.assumeIsolated {
            log.info("update \(version, privacy: .public) downloaded; installs when muesli is idle")
            hold(version: version, install: install)
        }
        return true
    }

    /// The last stop before the app is asked to quit for an install, whichever
    /// way it was started (also "Install and Relaunch" in Sparkle's window). If
    /// a meeting began in the meantime, or one is about to (the start prompt
    /// is open, a start was just committed), the relaunch waits for it.
    /// Letting it pass is the approval: no meeting can start after that.
    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                             untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        nonisolated(unsafe) let install = installHandler
        return MainActor.assumeIsolated {
            var blocker = blocker()
            if blocker == .windowOpen { blocker = nil }
            // No blocker and still no approval: a start is reserved.
            if blocker == nil, !gate.approveRelaunch() { blocker = .meeting }
            guard let blocker else { return false }
            // An approval given when the install was started no longer holds.
            gate.relaunchCalledOff()
            log.info("relaunch for \(version, privacy: .public) postponed: muesli is busy")
            hold(version: version, install: install)
            HUD.shared.show(blocker.waitMessage(version: version), delay: 4)
            return true
        }
    }

    /// Sparkle is about to tell its installer to go on, on every path (also
    /// one that skipped the question above). The quit request follows.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        MainActor.assumeIsolated { _ = gate.approveRelaunch() }
    }

    /// The update came to nothing: meetings can start again.
    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        MainActor.assumeIsolated { gate.relaunchCalledOff() }
    }
}

/// Only for an update that cannot be installed silently (Sparkle then shows
/// its own window). muesli has no Dock icon, so that window can end up behind
/// other windows. Sparkle asks such apps to remind the user themselves: the
/// HUD says so once, and the menu item names the update.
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
