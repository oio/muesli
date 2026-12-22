//
//  AppUpdaterTests.swift
//  muesliTests
//

import CoreServices
import Foundation
import Testing
@testable import muesli

struct AppUpdaterTests {
    @Test func placeholderAndMangledKeysAreNotUsable() {
        #expect(!UpdatePolicy.isUsablePublicKey(nil))
        #expect(!UpdatePolicy.isUsablePublicKey(""))
        #expect(!UpdatePolicy.isUsablePublicKey(UpdatePolicy.publicKeyPlaceholder))
        #expect(!UpdatePolicy.isUsablePublicKey("not base64 !"))
        // Valid base64, wrong length (16 bytes).
        #expect(!UpdatePolicy.isUsablePublicKey(Data(repeating: 7, count: 16).base64EncodedString()))
    }

    @Test func a32ByteKeyIsUsable() {
        #expect(UpdatePolicy.isUsablePublicKey(Data(repeating: 7, count: 32).base64EncodedString()))
    }

    @Test func feedMustBeHTTPS() {
        #expect(UpdatePolicy.isUsableFeed("https://muesli.oio.party/appcast.xml"))
        #expect(!UpdatePolicy.isUsableFeed("http://muesli.oio.party/appcast.xml"))
        #expect(!UpdatePolicy.isUsableFeed(nil))
        #expect(!UpdatePolicy.isUsableFeed(""))
    }

    @Test func scheduledChecksWaitForTheMeetingToEnd() {
        #expect(UpdatePolicy.mayCheck(userInitiated: false, meetingActive: false))
        #expect(!UpdatePolicy.mayCheck(userInitiated: false, meetingActive: true))
        #expect(UpdatePolicy.mayCheck(userInitiated: true, meetingActive: true))
    }

    @Test func menuTitleNamesAPendingUpdate() {
        #expect(UpdatePolicy.menuTitle(pendingVersion: nil) == "Check for Updates…")
        #expect(UpdatePolicy.menuTitle(pendingVersion: "1.0.2") == "Install Update (1.0.2)…")
        // A downloaded update that waits for muesli to be idle comes first.
        #expect(UpdatePolicy.menuTitle(readyVersion: "1.0.3", pendingVersion: nil) == "Restart to Update (1.0.3)")
        #expect(UpdatePolicy.menuTitle(readyVersion: "1.0.3", pendingVersion: "1.0.3") == "Restart to Update (1.0.3)")
    }

    // MARK: - "muesli has been updated!"

    @Test func theMessageIsTheOwnersWording() {
        #expect(UpdatePolicy.updatedMessage == "muesli has been updated!")
    }

    @Test func firstLaunchEverSaysNothing() {
        #expect(UpdatePolicy.updatedVersion(last: nil, current: "1.0.3") == nil)
    }

    @Test func sameVersionSaysNothing() {
        #expect(UpdatePolicy.updatedVersion(last: "1.0.3", current: "1.0.3") == nil)
    }

    @Test func newerVersionIsAnnounced() {
        #expect(UpdatePolicy.updatedVersion(last: "1.0.2", current: "1.0.3") == "1.0.3")
        // Compared as numbers, not as text.
        #expect(UpdatePolicy.updatedVersion(last: "1.0.9", current: "1.0.10") == "1.0.10")
        #expect(UpdatePolicy.updatedVersion(last: "1.0.10", current: "1.1") == "1.1")
    }

    @Test func olderVersionSaysNothing() {
        #expect(UpdatePolicy.updatedVersion(last: "1.0.10", current: "1.0.9") == nil)
    }

    /// A copy from before muesli remembered its version has no last version,
    /// but it has run: its first launch of this version is an update.
    @Test func aCopyThatRanBeforeIsAnUpdate() {
        #expect(UpdatePolicy.updatedVersion(last: nil, current: "1.0.3", ranBefore: true) == "1.0.3")
    }

    @Test func launchesAreRememberedSoTheMessageShowsOnce() throws {
        let suite = "muesli-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(UpdatePolicy.noteLaunch(current: "1.0.2", defaults: defaults) == nil)   // first install
        #expect(UpdatePolicy.noteLaunch(current: "1.0.2", defaults: defaults) == nil)   // plain relaunch
        #expect(UpdatePolicy.noteLaunch(current: "1.0.3", defaults: defaults) == "1.0.3")
        #expect(UpdatePolicy.noteLaunch(current: "1.0.3", defaults: defaults) == nil)   // only once
        #expect(UpdatePolicy.noteLaunch(current: nil, defaults: defaults) == nil)
        #expect(defaults.string(forKey: UpdatePolicy.lastLaunchedVersionKey) == "1.0.3")
    }

    @Test func aCopyWithSparkleStateButNoRememberedVersionIsAnUpdate() throws {
        let suite = "muesli-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Date(), forKey: "SULastCheckTime")

        #expect(UpdatePolicy.noteLaunch(current: "1.0.3", defaults: defaults) == "1.0.3")
        #expect(UpdatePolicy.noteLaunch(current: "1.0.3", defaults: defaults) == nil)
    }

    // MARK: - Installing when idle

    @MainActor final class Scene {
        var blocker: UpdateBlocker?
        var installs = 0
        var clock: TimeInterval = 1_000
        lazy var gate = RelaunchGate(now: { [unowned self] in self.clock })
        lazy var deferred = DeferredInstall(blocker: { [unowned self] in self.blocker }, gate: gate)
        func hold(_ version: String = "1.0.3") {
            deferred.hold(version: version) { [unowned self] in self.installs += 1 }
        }
    }

    @Test @MainActor func nothingPendingDoesNothing() {
        let scene = Scene()
        #expect(scene.deferred.poll() == .nothingPending)
        #expect(scene.deferred.installNow() == .nothingPending)
        #expect(!scene.deferred.isPending)
    }

    @Test @MainActor func anIdleAppInstallsAfterTwoQuietPolls() {
        let scene = Scene()
        scene.hold()
        #expect(scene.deferred.isPending)
        #expect(scene.deferred.version == "1.0.3")
        #expect(scene.installs == 0)            // holding alone never installs
        #expect(scene.deferred.poll() == .waiting)
        #expect(scene.installs == 0)
        #expect(scene.deferred.poll() == .started)
        #expect(scene.installs == 1)
        #expect(!scene.deferred.isPending)
        #expect(scene.deferred.version == nil)
        #expect(scene.deferred.poll() == .nothingPending)
        #expect(scene.installs == 1)            // once
    }

    @Test @MainActor func aMeetingDefersTheInstallUntilItIsOver() {
        let scene = Scene()
        scene.blocker = .meeting
        scene.hold()
        for _ in 0..<10 { #expect(scene.deferred.poll() == .blocked(.meeting)) }
        #expect(scene.installs == 0)
        // The meeting ends and its refinement starts: still busy.
        scene.blocker = .refining
        #expect(scene.deferred.poll() == .blocked(.refining))
        #expect(scene.installs == 0)
        scene.blocker = nil
        #expect(scene.deferred.poll() == .waiting)
        #expect(scene.deferred.poll() == .started)
        #expect(scene.installs == 1)
    }

    @Test @MainActor func gettingBusyAgainStartsTheQuietCountAgain() {
        let scene = Scene()
        scene.hold()
        #expect(scene.deferred.poll() == .waiting)
        scene.blocker = .meeting                // a meeting starts between two polls
        #expect(scene.deferred.poll() == .blocked(.meeting))
        scene.blocker = nil
        #expect(scene.deferred.poll() == .waiting)
        #expect(scene.installs == 0)
        #expect(scene.deferred.poll() == .started)
        #expect(scene.installs == 1)
    }

    @Test @MainActor func anOpenWindowDefersAScheduledInstall() {
        let scene = Scene()
        scene.blocker = .windowOpen
        scene.hold()
        #expect(scene.deferred.poll() == .blocked(.windowOpen))
        #expect(scene.deferred.poll() == .blocked(.windowOpen))
        #expect(scene.installs == 0)
    }

    @Test @MainActor func theMenuInstallsRightAwayButNeverDuringAMeetingOrRefinement() {
        let scene = Scene()
        scene.blocker = .meeting
        scene.hold()
        #expect(scene.deferred.installNow() == .blocked(.meeting))
        scene.blocker = .refining
        #expect(scene.deferred.installNow() == .blocked(.refining))
        #expect(scene.installs == 0)
        #expect(scene.deferred.isPending)
        // An open window is the person's own; they asked for the restart.
        scene.blocker = .windowOpen
        #expect(scene.deferred.installNow() == .started)
        #expect(scene.installs == 1)

        scene.blocker = nil
        scene.hold("1.0.4")
        #expect(scene.deferred.installNow() == .started)   // no quiet polls needed
        #expect(scene.installs == 2)
    }

    @Test @MainActor func aNewerDownloadReplacesTheHeldOne() {
        let scene = Scene()
        var second = 0
        scene.hold("1.0.3")
        #expect(scene.deferred.poll() == .waiting)
        scene.deferred.hold(version: "1.0.4") { second += 1 }
        #expect(scene.deferred.version == "1.0.4")
        #expect(scene.deferred.poll() == .waiting)          // the count started again
        #expect(scene.deferred.poll() == .started)
        #expect(scene.installs == 0)
        #expect(second == 1)
    }

    // MARK: - Finding 2 (oio #20): a meeting start and a relaunch exclude each other

    @Test @MainActor func finding2_aCommittedStartHoldsTheRelaunchBack() {
        let scene = Scene()
        scene.hold()
        #expect(scene.deferred.poll() == .waiting)
        // Return in the start prompt: the prompt is gone and the session
        // does not say "starting" yet, so the app's own blocker sees nothing.
        #expect(scene.gate.reserveStart())
        #expect(scene.blocker == nil)
        for _ in 0..<5 { #expect(scene.deferred.poll() == .blocked(.meeting)) }
        #expect(scene.deferred.installNow() == .blocked(.meeting))
        #expect(scene.installs == 0)
        #expect(!scene.gate.relaunchApproved)
        // The meeting records, then ends; only then the update goes in.
        scene.blocker = .meeting
        scene.gate.releaseStart()
        #expect(scene.deferred.poll() == .blocked(.meeting))
        scene.blocker = nil
        #expect(scene.deferred.poll() == .waiting)
        #expect(scene.deferred.poll() == .started)
        #expect(scene.installs == 1)
    }

    /// Sparkle asks the app to quit some time after the install was let
    /// go. Until then nothing may start.
    @Test @MainActor func finding2_startIsRefusedBetweenTheApprovalAndTheQuit() {
        let scene = Scene()
        scene.hold()
        #expect(scene.deferred.poll() == .waiting)
        #expect(scene.gate.reserveStart())       // still fine: nothing approved
        scene.gate.releaseStart()
        #expect(scene.deferred.poll() == .started)
        #expect(scene.installs == 1)
        // The quit request has not arrived yet.
        #expect(scene.gate.relaunchApproved)
        #expect(!scene.gate.reserveStart())
        #expect(!scene.gate.startReserved)
        scene.clock += 30
        #expect(!scene.gate.reserveStart())
        #expect(UpdatePolicy.updatingMessage == "updating muesli…")
    }

    /// A postponed install is resumed through the held closure, and Sparkle
    /// does not ask its delegate again: running it is the approval. The
    /// same goes for "Restart to Update".
    @Test @MainActor func finding2_thePostponedContinuationAndTheMenuApproveToo() {
        let scene = Scene()
        scene.blocker = .meeting
        scene.hold()                              // as shouldPostponeRelaunchForUpdate does
        #expect(scene.deferred.poll() == .blocked(.meeting))
        #expect(scene.gate.reserveStart())        // meetings still start while it waits
        scene.gate.releaseStart()
        scene.blocker = nil
        #expect(scene.deferred.poll() == .waiting)
        #expect(scene.deferred.poll() == .started)
        #expect(!scene.gate.reserveStart())

        let menu = Scene()
        menu.blocker = .windowOpen                // Settings open: the person asked anyway
        menu.hold()
        #expect(menu.deferred.installNow() == .started)
        #expect(menu.installs == 1)
        #expect(!menu.gate.reserveStart())
    }

    @Test @MainActor func finding2_startsAreFineAgainWhenTheInstallFailsOrNeverQuits() {
        let scene = Scene()
        scene.hold()
        #expect(scene.deferred.installNow() == .started)
        #expect(!scene.gate.reserveStart())
        scene.gate.relaunchCalledOff()            // Sparkle reported an error, or postponed
        #expect(scene.gate.reserveStart())
        scene.gate.releaseStart()

        scene.hold("1.0.4")
        #expect(scene.deferred.installNow() == .started)
        scene.clock += RelaunchGate.approvalLifetime - 1
        #expect(!scene.gate.reserveStart())
        scene.clock += 1                          // no quit followed: the install is stuck
        #expect(!scene.gate.relaunchApproved)
        #expect(scene.gate.reserveStart())
    }

    /// Sparkle's quit request can come any time after the approval, also
    /// after starts are allowed again. It never stops a meeting: it is
    /// cancelled and muesli quits when it is idle.
    @Test @MainActor func finding2_aLateTerminationNeverCutsAMeetingOff() {
        let scene = Scene()
        func answer(busy: Bool, person: Bool = false, shutdown: Bool = false) -> RelaunchGate.TerminationAnswer {
            scene.gate.terminationAnswer(busy: busy, askedByPerson: person, systemShutdown: shutdown)
        }
        // No update in sight: a quit during a meeting stops and saves it, as before.
        #expect(answer(busy: true) == .proceed)
        scene.hold()
        #expect(scene.deferred.installNow() == .started)
        // The quit does not come. After the limit a meeting starts.
        scene.clock += RelaunchGate.approvalLifetime + 1
        #expect(scene.gate.reserveStart())
        // Now it comes, while the start is committed, then while it records.
        #expect(answer(busy: true) == .whenIdle)
        scene.gate.releaseStart()
        #expect(answer(busy: true) == .whenIdle)
        // Also after Sparkle said the update came to nothing: a request can
        // still be on its way.
        scene.gate.relaunchCalledOff()
        #expect(answer(busy: true) == .whenIdle)
        // Idle: the quit goes through and the update is installed.
        #expect(answer(busy: false) == .proceed)
        // The person's own Quit and a logout are never held back.
        #expect(answer(busy: true, person: true) == .proceed)
        #expect(answer(busy: true, shutdown: true) == .proceed)
    }

    // Review of oio #21, round 2, points 1 and 7.

    private func quitEvent(reason: Int? = nil, asAttribute: Bool = false) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                           eventID: AEEventID(kAEQuitApplication),
                                           targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        if let reason {
            let descriptor = NSAppleEventDescriptor(enumCode: OSType(reason))
            if asAttribute {
                event.setAttribute(descriptor, forKeyword: AEKeyword(kAEQuitReason))
            } else {
                event.setParam(descriptor, forKeyword: AEKeyword(kAEQuitReason))
            }
        }
        return event
    }

    @Test func finding2_aLogoutRestartOrShutdownIsToldFromAPlainQuit() {
        // What Sparkle's installer (or AppleScript) sends: no reason.
        #expect(!UpdatePolicy.isSystemShutdown(quitEvent: quitEvent()))
        #expect(!UpdatePolicy.isSystemShutdown(quitEvent: nil))
        // The reason is a parameter of the event (AERegistry.h).
        for reason in [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart,
                       kAEShowShutdownDialog, kAEShutDown] {
            #expect(UpdatePolicy.isSystemShutdown(quitEvent: quitEvent(reason: Int(reason))))
            #expect(UpdatePolicy.isSystemShutdown(quitEvent: quitEvent(reason: Int(reason), asAttribute: true)))
        }
        // A reason nobody documented is not taken for a shutdown.
        #expect(!UpdatePolicy.isSystemShutdown(quitEvent: quitEvent(reason: 0x3F3F3F3F)))
    }

    @MainActor final class QuitScene {
        let gate = RelaunchGate(now: { 1_000 })
        var busy = true
        var quits = 0
        var waits = 0
        /// The meeting ends after this many looks.
        var idleAfterWaits = 3
        lazy var deferral = UpdateQuitDeferral(
            gate: gate,
            busy: { [weak self] in self?.busy ?? false },
            quit: { [weak self] in self?.quits += 1 },
            wait: { [weak self] in
                if let self {
                    self.waits += 1
                    if self.waits >= self.idleAfterWaits { self.busy = false }
                }
                await Task.yield()
            })
    }

    @Test @MainActor func finding2_anUpdatesQuitDuringAMeetingIsCancelledAndDoneWhenIdle() async {
        let scene = QuitScene()
        // No update was ever let go: a quit request is a quit.
        #expect(!scene.deferral.shouldCancel(askedByPerson: false, quitEvent: quitEvent()))
        #expect(scene.deferral.waiting == nil)
        #expect(scene.gate.approveRelaunch())
        // The update's quit arrives during the meeting, and again.
        #expect(scene.deferral.shouldCancel(askedByPerson: false, quitEvent: quitEvent()))
        let waiting = scene.deferral.waiting
        #expect(waiting != nil)
        #expect(scene.deferral.shouldCancel(askedByPerson: false, quitEvent: quitEvent()))
        #expect(scene.deferral.waiting == waiting)      // one wait, not two
        #expect(scene.quits == 0)
        await waiting?.value
        // The meeting ended: muesli quit once, by itself.
        #expect(scene.waits == 3)
        #expect(scene.quits == 1)
        #expect(scene.deferral.waiting == nil)
        // That quit finds muesli idle and goes through.
        #expect(!scene.deferral.shouldCancel(askedByPerson: false, quitEvent: quitEvent()))
    }

    @Test @MainActor func finding2_aLogoutOrTheMenusQuitDuringAMeetingIsNeverCancelled() {
        let scene = QuitScene()
        #expect(scene.gate.approveRelaunch())
        #expect(!scene.deferral.shouldCancel(askedByPerson: false,
                                             quitEvent: quitEvent(reason: Int(kAEReallyLogOut))))
        #expect(!scene.deferral.shouldCancel(askedByPerson: false,
                                             quitEvent: quitEvent(reason: Int(kAEShutDown), asAttribute: true)))
        #expect(!scene.deferral.shouldCancel(askedByPerson: true, quitEvent: quitEvent()))
        #expect(scene.deferral.waiting == nil)
        #expect(scene.quits == 0)
    }

    @Test @MainActor func finding2_aReservedStartCannotBeApprovedOver() {
        let gate = RelaunchGate()
        #expect(gate.reserveStart())
        #expect(!gate.approveRelaunch())
        #expect(!gate.relaunchApproved)
        gate.releaseStart()
        #expect(gate.approveRelaunch())
        #expect(gate.relaunchApproved)
    }

    /// The open start prompt is a meeting about to start, not a window like
    /// Settings: "Restart to Update" does not pass it either.
    @Test @MainActor func finding2_theOpenStartPromptBlocksEvenARestartFromTheMenu() {
        func blocker(meeting: Bool = false, prompt: Bool = false, reserved: Bool = false,
                     refining: Bool = false, recapping: Bool = false, settings: Bool = false) -> UpdateBlocker? {
            UpdatePolicy.blocker(meetingActive: meeting, startPromptOpen: prompt, startReserved: reserved,
                                 refining: refining, recapping: recapping, settingsInUse: settings)
        }
        #expect(blocker() == nil)
        #expect(blocker(prompt: true) == .meeting)
        #expect(blocker(reserved: true) == .meeting)
        #expect(blocker(meeting: true, refining: true) == .meeting)
        #expect(blocker(refining: true, recapping: true, settings: true) == .refining)
        #expect(blocker(recapping: true) == .recapping)
        #expect(blocker(settings: true) == .windowOpen)

        let scene = Scene()
        scene.blocker = blocker(prompt: true, settings: true)
        scene.hold()
        #expect(scene.deferred.installNow() == .blocked(.meeting))
        #expect(scene.installs == 0)
        // Settings alone still does not hold a restart the person chose.
        scene.blocker = blocker(settings: true)
        #expect(scene.deferred.installNow() == .started)
    }

    @Test func waitMessagesNameTheVersionAndTheReason() {
        #expect(UpdateBlocker.meeting.waitMessage(version: "1.0.3") == "muesli 1.0.3 installs after the meeting")
        #expect(UpdateBlocker.refining.waitMessage(version: "1.0.3") == "muesli 1.0.3 installs after the refinement")
        #expect(UpdateBlocker.recapping.waitMessage(version: "1.0.3") == "muesli 1.0.3 installs after the recap")
    }

    /// The tests are hosted in the app, so `Bundle.main` is muesli.app: this
    /// reads the Info.plist the build produced from Config/muesli-Info.plist.
    @Test func builtAppDeclaresTheFeedAndAKey() {
        let info = Bundle.main
        #expect(info.object(forInfoDictionaryKey: "SUFeedURL") as? String
                == "https://muesli.oio.party/appcast.xml")
        #expect(info.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? Bool == true)
        #expect(info.object(forInfoDictionaryKey: "SUScheduledCheckInterval") as? Int == 21600)
        // Updates install without asking.
        #expect(info.object(forInfoDictionaryKey: "SUAllowsAutomaticUpdates") as? Bool == true)
        #expect(info.object(forInfoDictionaryKey: "SUAutomaticallyUpdate") as? Bool == true)
        let key = info.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        #expect(key != nil)
        #expect(key == UpdatePolicy.publicKeyPlaceholder || UpdatePolicy.isUsablePublicKey(key))
    }

    /// Review #12, S3: the feed is signed and the app takes no other. Sparkle refuses to
    /// start the updater when `SURequireSignedFeed` is set without
    /// `SUVerifyUpdateBeforeExtraction`, so the two go together.
    @Test func builtAppTakesOnlyASignedFeed() {
        let info = Bundle.main
        #expect(info.object(forInfoDictionaryKey: "SURequireSignedFeed") as? Bool == true)
        #expect(info.object(forInfoDictionaryKey: "SUVerifyUpdateBeforeExtraction") as? Bool == true)
        // Left at Sparkle's defaults on purpose: after 20 days of a feed that does not verify,
        // Sparkle still installs an app update whose archive is signed with the update key.
        // 0 would turn that off, and with it every way back from a lost key.
        #expect(info.object(forInfoDictionaryKey: "SUSignedFeedFailureExpirationInterval") == nil)
        // The updater reads the feed over HTTPS from our own host only.
        #expect(info.object(forInfoDictionaryKey: "SUEnableJavaScript") == nil)
    }
}
