//
//  AppUpdaterTests.swift
//  muesliTests
//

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
    }

    /// The tests are hosted in the app, so `Bundle.main` is muesli.app: this
    /// reads the Info.plist the build produced from Config/muesli-Info.plist.
    @Test func builtAppDeclaresTheFeedAndAKey() {
        let info = Bundle.main
        #expect(info.object(forInfoDictionaryKey: "SUFeedURL") as? String
                == "https://muesli.oio.party/appcast.xml")
        #expect(info.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? Bool == true)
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
