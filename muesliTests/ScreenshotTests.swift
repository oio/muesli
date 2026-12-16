//
//  ScreenshotTests.swift
//  muesliTests
//
//  Screenshot entries in the transcript, file naming, the
//  hotkey value and the capture step (against a fake capturer).
//

import AppKit
import Carbon
import Foundation
import Testing
@testable import muesli

struct ScreenshotTests {
    private func makeWriter(name: String? = nil) throws -> MeetingTranscriptWriter {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-shot-tests-\(UUID().uuidString)")
        var comps = DateComponents()
        (comps.year, comps.month, comps.day, comps.hour, comps.minute) = (2026, 8, 6, 14, 32)
        return try MeetingTranscriptWriter(folder: dir, date: Calendar.current.date(from: comps)!)
    }

    // MARK: transcript

    @Test func incrementalFileHasImageLineBetweenSpeech() throws {
        let w = try makeWriter()
        try w.append(start: 1, end: 2, label: "You", text: "Before.")
        try w.appendScreenshot(at: 754, relativePath: "screenshots/00.12.34-1.png")
        try w.append(start: 760, end: 761, label: "You", text: "After.")
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(md.contains("[00:00:01] You: Before."))
        #expect(md.contains("[00:12:34] Screenshot: ![Screenshot](<screenshots/00.12.34-1.png>)"))
        #expect(md.contains("[00:12:40] You: After."))
        let shot = md.range(of: "![Screenshot]")!.lowerBound
        #expect(md.range(of: "Before.")!.lowerBound < shot)
        #expect(shot < md.range(of: "After.")!.lowerBound)
    }

    @Test func finalizeSortsScreenshotWithSpeech() throws {
        let w = try makeWriter()
        try w.append(start: 30, end: 31, label: "Them", text: "Later.")
        try w.appendScreenshot(at: 10, relativePath: "screenshots/00.00.10-1.png")
        try w.append(start: 2, end: 3, label: "You", text: "Early.")
        try w.finalize(duration: 60, modelLine: "m")
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        let early = md.range(of: "Early.")!.lowerBound
        let shot = md.range(of: "[00:00:10] Screenshot:")!.lowerBound
        let later = md.range(of: "Later.")!.lowerBound
        #expect(early < shot && shot < later)
        #expect(w.screenshotCount == 1)
    }

    @Test func screenshotDoesNotMergeSpeechParagraphs() throws {
        let w = try makeWriter()
        try w.append(start: 1, end: 2, label: "You", text: "One.")
        try w.appendScreenshot(at: 2.5, relativePath: "screenshots/00.00.02-1.png")
        try w.append(start: 3, end: 4, label: "You", text: "Two.")
        try w.finalize(duration: 60, modelLine: "m")
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(md.contains("[00:00:01] You: One.\n\n[00:00:02] Screenshot: ![Screenshot]"))
        #expect(md.contains("[00:00:03] You: Two."))
    }

    // MARK: paths

    @Test func screenshotPathIsInTheMeetingFolder() throws {
        let w = try makeWriter()
        let (url, rel) = try w.reserveScreenshotURL(at: 754)
        #expect(url.deletingLastPathComponent().lastPathComponent == "screenshots")
        #expect(url.deletingLastPathComponent().deletingLastPathComponent().path == w.folderURL.path)
        #expect(url.lastPathComponent == "00.12.34-1.png")
        #expect(rel == "screenshots/00.12.34-1.png")
        #expect(FileManager.default.fileExists(atPath: w.screenshotsFolderURL.path))
    }

    @Test func screenshotsAreNumberedThroughTheMeeting() throws {
        let w = try makeWriter()
        let first = try w.reserveScreenshotURL(at: 5)
        let second = try w.reserveScreenshotURL(at: 5.4)     // same second: no collision
        let third = try w.reserveScreenshotURL(at: 135)
        #expect(first.relativePath == "screenshots/00.00.05-1.png")
        #expect(second.relativePath == "screenshots/00.00.05-2.png")
        #expect(third.relativePath == "screenshots/00.02.15-3.png")
    }

    // MARK: shortcut

    @Test func defaultShortcutIsShiftCommand7() {
        let d = ScreenshotShortcut.default
        #expect(d.displayString == "⇧⌘7")
        #expect(d.isValid)
    }

    @Test func shortcutParsingFromEvent() {
        let s = ScreenshotShortcut.from(keyCode: 0, flags: [.command, .option])
        #expect(s == ScreenshotShortcut(keyCode: 0, modifiers: UInt32(cmdKey | optionKey)))
        #expect(s?.displayString == "⌥⌘A")
        #expect(ScreenshotShortcut.from(keyCode: 0, flags: []) == nil)          // no modifier
        #expect(ScreenshotShortcut.from(keyCode: 0, flags: [.shift]) == nil)    // shift alone
        #expect(ScreenshotShortcut.from(keyCode: 200, flags: [.command]) == nil) // unnamed key
    }

    @Test func shortcutStoreRoundTripAndFallback() {
        let suite = "muesli-shortcut-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ScreenshotShortcutStore(defaults: defaults)
        #expect(store.load() == .default)
        let custom = ScreenshotShortcut(keyCode: 101, modifiers: UInt32(controlKey))
        store.save(custom)
        #expect(store.load() == custom)
        defaults.set(Data("garbage".utf8), forKey: ScreenshotShortcutStore.key)
        #expect(store.load() == .default)
        store.save(ScreenshotShortcut(keyCode: 26, modifiers: UInt32(shiftKey)))   // invalid
        #expect(store.load() == .default)
    }

    // MARK: capture step

    private final class FakeCapturer: ScreenCapturing, @unchecked Sendable {
        var granted: Bool
        var png: Data?
        private(set) var requested = 0
        init(granted: Bool, png: Data? = Data([0x89, 0x50, 0x4E, 0x47])) {
            self.granted = granted
            self.png = png
        }
        var hasPermission: Bool { granted }
        func requestPermission() { requested += 1 }
        func capturePNG() async throws -> Data {
            guard let png else { throw ScreenCaptureError.noDisplay }
            return png
        }
    }

    @Test @MainActor func takeWritesPngAndTranscriptEntry() async throws {
        let w = try makeWriter()
        let outcome = await ScreenshotTaker.take(at: 61, into: w, using: FakeCapturer(granted: true))
        #expect(outcome == .added(relativePath: "screenshots/00.01.01-1.png"))
        let png = w.screenshotsFolderURL.appendingPathComponent("00.01.01-1.png")
        #expect(try Data(contentsOf: png) == Data([0x89, 0x50, 0x4E, 0x47]))
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(md.contains("[00:01:01] Screenshot: ![Screenshot](<screenshots/00.01.01-1.png>)"))
    }

    @Test @MainActor func missingPermissionRequestsAndWritesNothing() async throws {
        let w = try makeWriter()
        let fake = FakeCapturer(granted: false)
        let outcome = await ScreenshotTaker.take(at: 1, into: w, using: fake)
        #expect(outcome == .needsPermission)
        #expect(fake.requested == 1)
        #expect(w.screenshotCount == 0)
        #expect(!FileManager.default.fileExists(atPath: w.screenshotsFolderURL.path))
    }

    @Test @MainActor func captureFailureIsReportedNotThrown() async throws {
        let w = try makeWriter()
        let outcome = await ScreenshotTaker.take(at: 1, into: w, using: FakeCapturer(granted: true, png: nil))
        guard case .failed = outcome else { Issue.record("expected failure"); return }
        #expect(w.screenshotCount == 0)
    }

    @Test @MainActor func meetingFinalizedDuringCaptureDropsTheEntry() async throws {
        let w = try makeWriter()
        let outcome = await ScreenshotTaker.take(at: 1, into: w, using: FakeCapturer(granted: true),
                                                 stillRecording: { false })
        #expect(outcome == .notRecording)
        #expect(w.screenshotCount == 0)
    }

    @Test func hudMessages() {
        #expect(ScreenshotOutcome.notRecording.hudMessage == "start a meeting to add screenshots")
        #expect(ScreenshotOutcome.added(relativePath: "x").hudMessage == "screenshot added")
    }
}
