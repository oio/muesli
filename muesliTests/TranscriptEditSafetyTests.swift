//
//  TranscriptEditSafetyTests.swift
//  muesliTests
//
//  What a person typed into a transcript is never thrown away. One group of
//  tests per finding of the correctness review (oio #20), fixed in oio #21.
//

import Foundation
import Testing
@testable import muesli

struct TranscriptEditSafetyTests {
    private static let recap = "They agreed.\n\n### Action items\n\n**You**\n- [ ] Send it"
    private static let handwritten = "## Recap\n\nWe decided to ship on Friday.\n- Alex signs the contract\n\n"

    private func liveWriter() throws -> MeetingTranscriptWriter {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-edit-safety-tests-\(UUID().uuidString)")
        return try MeetingTranscriptWriter(folder: dir, date: Date(timeIntervalSince1970: 1_800_000_000),
                                           contextTitle: "Budget call")
    }

    private func finishedWriter() throws -> MeetingTranscriptWriter {
        let w = try liveWriter()
        try w.append(start: 1, end: 2, label: "You", text: "Live line.")
        try w.append(start: 30, end: 32, label: "Them", text: "Their line.")
        try w.finalize(duration: 65, modelLine: "parakeet (gateway)")
        return w
    }

    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    /// An editor that saves by writing a new file over the old one.
    private func saveByReplacement(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// An editor that saves into the file that is there.
    private func appendInPlace(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    private func recordedCopy(of w: MeetingTranscriptWriter) -> URL {
        w.folderURL.appendingPathComponent("transcript (recorded).md")
    }

    /// The refinement finds the saved transcript edited and writes its copy.
    private func refinedCopy(of w: MeetingTranscriptWriter) throws -> URL {
        try saveByReplacement("# My notes\n", to: w.fileURL)
        w.segments = [.init(start: 1, end: 2, label: "You", text: "Refined line.")]
        let side = try w.rewriteFinal(duration: 65, modelLine: "nemotron")
        #expect(side.lastPathComponent == "transcript (refined).md")
        return side
    }

    // MARK: Finding 1: a recap the user wrote is never replaced

    @Test func finding1_aHandwrittenRecapAboveTheTranscriptIsNeverReplaced() throws {
        let w = try finishedWriter()
        let edited = try read(w.fileURL)
            .replacingOccurrences(of: "## Transcript", with: Self.handwritten + "## Transcript")
        try saveByReplacement(edited, to: w.fileURL)
        w.setRecap(Self.recap)
        #expect(try read(w.fileURL) == edited)
    }

    @Test func finding1_aHandwrittenRecapInTheRefinedCopyAndInARewrittenFileIsNeverReplaced() throws {
        let w = try finishedWriter()
        let side = try refinedCopy(of: w)
        let own = "# My notes\n\n## Recap\n\nMine.\n"
        try saveByReplacement(own, to: w.fileURL)
        let editedSide = try read(side)
            .replacingOccurrences(of: "## Transcript", with: Self.handwritten + "## Transcript")
        try saveByReplacement(editedSide, to: side)
        w.setRecap(Self.recap)
        #expect(try read(w.fileURL) == own)
        #expect(try read(side) == editedSide)
    }

    @Test func finding1_aRecapOfTheAppsThatTheUserEditedIsNotReplaced() throws {
        let w = try finishedWriter()
        w.setRecap(Self.recap)
        let edited = try read(w.fileURL)
            .replacingOccurrences(of: "They agreed.", with: "They agreed, and Alex pays.")
        try saveByReplacement(edited, to: w.fileURL)
        w.setRecap("Another one.")
        #expect(try read(w.fileURL) == edited)
    }

    @Test func finding1_theAppsOwnUnchangedRecapIsStillReplaced() throws {
        let w = try finishedWriter()
        w.setRecap(Self.recap)
        // An edit elsewhere in the file does not make the recap the user's.
        let edited = try read(w.fileURL).replacingOccurrences(of: "Live line.", with: "My line.")
        try saveByReplacement(edited, to: w.fileURL)
        w.setRecap("Another one.")
        let md = try read(w.fileURL)
        #expect(md.contains("## Recap\n\nAnother one.\n\n## Transcript\n\n[00:00:01] You: My line."))
        #expect(!md.contains("They agreed."))
    }

    // MARK: Finding 3: stopping never overwrites edits made while recording

    @Test func finding3_stoppingKeepsALiveFileThatAnEditorSavedByReplacement() throws {
        let w = try liveWriter()
        try w.append(start: 1, end: 2, label: "You", text: "First line.")
        let edited = try read(w.fileURL) + "My note, typed during the meeting.\n"
        try saveByReplacement(edited, to: w.fileURL)
        try w.append(start: 10, end: 12, label: "Them", text: "Second line.")
        try w.finalize(duration: 65, modelLine: "m")
        #expect(try read(w.fileURL) == edited)
        let final = try read(recordedCopy(of: w))
        #expect(final.contains("- Duration: 1m"))
        #expect(final.contains("[00:00:01] You: First line."))
        #expect(final.contains("[00:00:10] Them: Second line."))
    }

    @Test func finding3_stoppingKeepsALiveFileEditedInPlace() throws {
        let w = try liveWriter()
        try w.append(start: 1, end: 2, label: "You", text: "First line.")
        try appendInPlace("My note, typed during the meeting.\n", to: w.fileURL)
        let edited = try read(w.fileURL)
        try w.finalize(duration: 65, modelLine: "m")
        #expect(try read(w.fileURL) == edited)
        let final = try read(recordedCopy(of: w))
        #expect(final.contains("- Duration: 1m"))
        #expect(final.contains("[00:00:01] You: First line."))
    }

    @Test func finding3_nothingMoreIsAppendedIntoALiveFileTheUserEdited() throws {
        let w = try liveWriter()
        try w.append(start: 1, end: 2, label: "You", text: "First line.")
        try appendInPlace("My note, typed during the meeting.\n", to: w.fileURL)
        let edited = try read(w.fileURL)
        // Same speaker within the merge gap: the open paragraph is rewritten.
        try w.append(start: 3, end: 4, label: "You", text: "Second line.")
        try w.appendFailure(start: 10, end: 20, label: "Them")
        try w.appendScreenshot(at: 21, relativePath: "screenshots/00.00.21-1.png")
        #expect(try read(w.fileURL) == edited)
        // The recording goes on next to it, crash-safe as before.
        let live = try read(recordedCopy(of: w))
        #expect(live.hasPrefix("# Budget call\n"))
        #expect(live.contains("First line."))
        #expect(live.contains("Second line."))
        #expect(live.contains("transcription failed (Them, 10 s)"))
        #expect(live.contains("Screenshot: ![Screenshot](<screenshots/00.00.21-1.png>)"))
        try w.finalize(duration: 65, modelLine: "m")
        #expect(try read(w.fileURL) == edited)
        #expect(try read(recordedCopy(of: w)).contains("[00:00:01] You: First line. Second line."))
    }

    @Test func finding3_anUntouchedLiveFileIsFinalizedInPlace() throws {
        let w = try finishedWriter()
        #expect(try read(w.fileURL).contains("- Duration: 1m"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: w.folderURL.path) == ["transcript.md"])
    }

    // MARK: Finding 4: a save during the recap insert is never overwritten

    @Test func finding4_aSaveBetweenReadingAndReplacingIsMergedNotOverwritten() throws {
        let w = try finishedWriter()
        let url = w.fileURL
        var saves = 0
        // The editor saves once, at the worst moment: the app has read the
        // file and its new version is ready to replace it.
        w.willReplace = { destination in
            guard destination == url, saves == 0 else { return }
            saves += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            try (text + "\nMy note, saved just now.\n").write(to: url, atomically: true, encoding: .utf8)
        }
        let result = w.setRecap(Self.recap)
        #expect(saves == 1)
        #expect(result.written == [url])
        let md = try read(url)
        #expect(md.hasSuffix("\nMy note, saved just now.\n"))
        #expect(md.contains("## Recap\n\nThey agreed."))
        #expect(md.components(separatedBy: "## Recap").count == 2)
    }

    @Test func finding4_aFileThatKeepsBeingSavedIsLeftAlone() throws {
        let w = try finishedWriter()
        let url = w.fileURL
        var saves = 0
        w.willReplace = { _ in
            saves += 1
            try self.appendInPlace("note \(saves)\n", to: url)
        }
        let result = w.setRecap(Self.recap)
        #expect(saves == MeetingTranscriptWriter.recapAttempts)
        #expect(result.written.isEmpty)
        #expect(result.conflicted == [url])
        #expect(result.hasFailures)
        let md = try read(url)
        #expect(!md.contains("## Recap"))
        #expect(md.hasSuffix("note 1\nnote 2\nnote 3\n"))
        #expect(w.recap == nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: w.folderURL.path)
        #expect(names == ["transcript.md"])
    }

    @Test func finding4_aSaveRightBeforeTheRefinementReplacesTheFileGoesToTheCopy() throws {
        let w = try finishedWriter()
        let url = w.fileURL
        w.willReplace = { destination in
            guard destination == url else { return }
            try self.appendInPlace("My note.\n", to: url)
        }
        let written = try w.rewriteFinal(duration: 65, modelLine: "nemotron",
                                         segments: [.init(start: 1, end: 2, label: "You", text: "Refined line.")])
        #expect(written.lastPathComponent == "transcript (refined).md")
        #expect(try read(url).hasSuffix("My note.\n"))
        #expect(try read(url).contains("Live line."))
        #expect(try read(written).contains("Refined line."))
    }

    // MARK: Finding 7: a refinement that could not be saved is not the transcript

    @Test func finding7_aFailedRefinedWriteKeepsTheSavedSegmentsForTheRecap() throws {
        let w = try finishedWriter()
        let saved = try read(w.fileURL)
        let live = w.recapSource()
        let refined: [MeetingTranscriptWriter.Segment] = [
            .init(start: 1, end: 2, label: "You", text: "Refined line with a decision nobody saved.")
        ]
        // The disk refuses the write (the review's way: the temp path is taken).
        let tmp = w.folderURL.appendingPathComponent(".transcript.md.tmp")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) {
            try w.rewriteFinal(duration: 65, modelLine: "nemotron", segments: refined)
        }
        #expect(try read(w.fileURL) == saved)
        // What the recap is made from is what is on disk.
        #expect(w.recapSource() == live)
        #expect(w.recapSource().contains("Live line."))
        // Writes work again: the same call takes the segments.
        try FileManager.default.removeItem(at: tmp)
        #expect(try w.rewriteFinal(duration: 65, modelLine: "nemotron", segments: refined) == w.fileURL)
        #expect(w.recapSource() == "[00:00:01] You: Refined line with a decision nobody saved.\n")
    }

    // MARK: Finding 8: a recap that reached only one file is reported as that

    @Test func finding8_aFailedSecondRecapWriteIsReportedPerFile() throws {
        let w = try finishedWriter()
        let side = try refinedCopy(of: w)
        let sideBefore = try read(side)
        let tmp = w.folderURL.appendingPathComponent(".transcript (refined).md.tmp")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
        let result = w.setRecap(Self.recap)
        #expect(result.written == [w.fileURL])
        #expect(result.failed.map(\.url) == [side])
        #expect(result.hasFailures)
        #expect(try read(w.fileURL).contains("## Recap\n\nThey agreed."))
        #expect(try read(side) == sideBefore)
        // The log line names both, and does not claim nothing changed.
        #expect(result.summary.hasPrefix("recap written to transcript.md; transcript (refined).md could not be written ("))
        #expect(!result.summary.contains("left as it is"))
        // The HUD does not claim more than happened.
        #expect(result.hudMessage == "partial recap: 1 of 2 files")
        // Once the disk takes it, the copy gets the same recap.
        try FileManager.default.removeItem(at: tmp)
        let again = w.setRecap(Self.recap)
        #expect(again.written == [w.fileURL, side])
        #expect(!again.hasFailures)
        #expect(again.hudMessage == "recap added ✓")
        #expect(try read(side).contains("## Recap\n\nThey agreed."))
    }

    @Test func finding8_theFirstFileFailingDoesNotStopTheSecond() throws {
        let w = try finishedWriter()
        let side = try refinedCopy(of: w)
        let original = w.fileURL
        struct DiskFull: Error {}
        w.willReplace = { destination in
            if destination == original { throw DiskFull() }
        }
        let result = w.setRecap(Self.recap)
        #expect(result.written == [side])
        #expect(result.failed.map(\.url) == [original])
        #expect(try read(original) == "# My notes\n")
        #expect(try read(side).contains("## Recap\n\nThey agreed."))
        let names = try FileManager.default.contentsOfDirectory(atPath: w.folderURL.path)
        #expect(names.filter { $0.hasSuffix(".tmp") }.isEmpty)
    }

    @Test func finding8_theSummarySaysWhatHappenedToEachFile() {
        let a = URL(fileURLWithPath: "/m/transcript.md")
        let b = URL(fileURLWithPath: "/m/transcript (refined).md")
        typealias Write = MeetingTranscriptWriter.RecapWrite
        #expect(Write(written: [a, b]).summary == "recap written to transcript.md, transcript (refined).md")
        #expect(Write(written: [b], occupied: [a]).summary
                == "recap written to transcript (refined).md; transcript.md has a recap of the user's, left alone")
        #expect(Write(missing: [a]).summary == "no recap written; transcript.md is not where it was saved")
        #expect(Write(conflicted: [a]).summary == "no recap written; transcript.md kept being saved, left alone")
        #expect(!Write(written: [b], occupied: [a]).hasFailures)
        #expect(Write(written: [a], failed: [.init(url: b, reason: "disk full")]).hasFailures)
    }

    @Test func finding8_theHUDSaysWhenOnlySomeFilesGotTheRecap() {
        let a = URL(fileURLWithPath: "/m/transcript.md")
        let b = URL(fileURLWithPath: "/m/transcript (refined).md")
        typealias Write = MeetingTranscriptWriter.RecapWrite
        #expect(Write(written: [a, b]).hudMessage == "recap added ✓")
        #expect(Write(written: [a], missing: [b]).hudMessage == "recap added ✓")
        // The difference comes first: the HUD cuts a long line at its end.
        #expect(Write(written: [b], occupied: [a]).hudMessage == "partial recap: 1 of 2 files")
        #expect(Write(written: [a], conflicted: [b]).hudMessage == "partial recap: 1 of 2 files")
        #expect(Write(written: [a, b], failed: [.init(url: a, reason: "x")]).hudMessage
                == "partial recap: 2 of 3 files")
        #expect(Write(occupied: [a]).hudMessage == nil)
        #expect(Write().hudMessage == nil)
    }

    /// Review of oio #21, point 7.
    @Test func finding8_aFileThatCannotBeReadIsAFailureNotAMissingFile() throws {
        let w = try finishedWriter()
        let bytes = Data([0x23, 0x20, 0xFF, 0xFE, 0x0A])      // not UTF-8
        try bytes.write(to: w.fileURL)
        let result = w.setRecap(Self.recap)
        #expect(result.missing.isEmpty)
        #expect(result.failed.map(\.url) == [w.fileURL])
        #expect(result.hasFailures)
        #expect(result.summary == "no recap written; transcript.md could not be read (not UTF-8 text)")
        #expect(try Data(contentsOf: w.fileURL) == bytes)
    }

    // MARK: Review of oio #21, point 2: the app's stamp is of the file it wrote

    @Test func finding3_aReplacementDuringTheAppsOwnWriteIsAnEdit() throws {
        let w = try liveWriter()
        try w.append(start: 1, end: 2, label: "You", text: "First line.")
        let url = w.fileURL
        var edited: String?
        // The editor saves by replacement while the app is writing through
        // its handle: the path names the editor's file before the app looks.
        w.didWrite = { written in
            guard written == url, edited == nil else { return }
            edited = "# Budget call\n\nMy notes, saved during the app's write.\n"
            try? edited?.write(to: url, atomically: true, encoding: .utf8)
        }
        try w.append(start: 3, end: 4, label: "You", text: "Second line.")
        try w.append(start: 10, end: 12, label: "Them", text: "Third line.")
        try w.finalize(duration: 65, modelLine: "m")
        #expect(edited != nil)
        #expect(try read(url) == edited)
        let final = try read(recordedCopy(of: w))
        #expect(final.contains("[00:00:01] You: First line. Second line."))
        #expect(final.contains("[00:00:10] Them: Third line."))
    }

    @Test func finding3_aReplacementRightAfterTheFinalWriteIsAnEdit() throws {
        let w = try liveWriter()
        try w.append(start: 1, end: 2, label: "You", text: "Live line.")
        let url = w.fileURL
        let edited = "# Budget call\n\nMy notes, saved right after the meeting.\n"
        var saves = 0
        w.didWrite = { written in
            guard written == url, saves == 0 else { return }
            saves += 1
            try? edited.write(to: url, atomically: true, encoding: .utf8)
        }
        try w.finalize(duration: 65, modelLine: "m")
        w.didWrite = nil
        #expect(saves == 1)
        let side = try w.rewriteFinal(duration: 65, modelLine: "nemotron",
                                      segments: [.init(start: 1, end: 2, label: "You", text: "Refined line.")])
        #expect(side.lastPathComponent == "transcript (refined).md")
        #expect(try read(url) == edited)
    }

    @Test func finding4_aReplacementRightAfterTheRecapWriteIsAnEdit() throws {
        let w = try finishedWriter()
        let url = w.fileURL
        var edited: String?
        w.didWrite = { written in
            guard written == url, edited == nil else { return }
            edited = (try? String(contentsOf: url, encoding: .utf8)).map { $0 + "\nMy note.\n" }
            try? edited?.write(to: url, atomically: true, encoding: .utf8)
        }
        #expect(w.setRecap(Self.recap).written == [url])
        let side = try w.rewriteFinal(duration: 65, modelLine: "nemotron",
                                      segments: [.init(start: 1, end: 2, label: "You", text: "Refined line.")])
        #expect(side.lastPathComponent == "transcript (refined).md")
        #expect(try read(url) == edited)
    }

    // MARK: Review of oio #21, point 3: a side file never replaces a file that is there

    @Test func finding3_aRefinedNameThatIsTakenIsNeverWrittenOver() throws {
        let w = try finishedWriter()
        // The person renames the saved transcript to the very name the
        // refinement would use, and adds notes.
        let taken = w.folderURL.appendingPathComponent("transcript (refined).md")
        try FileManager.default.moveItem(at: w.fileURL, to: taken)
        try appendInPlace("\nMy personal notes.\n", to: taken)
        let personal = try read(taken)
        let refined: [MeetingTranscriptWriter.Segment] = [.init(start: 1, end: 2, label: "You", text: "Refined line.")]
        let side = try w.rewriteFinal(duration: 65, modelLine: "nemotron", segments: refined)
        #expect(side.lastPathComponent == "transcript (refined 2).md")
        #expect(try read(taken) == personal)
        #expect(try read(side).contains("Refined line."))
        #expect(!FileManager.default.fileExists(atPath: w.fileURL.path))
        // The recap goes into the app's copy and leaves the person's file alone.
        #expect(w.setRecap(Self.recap).written == [side])
        #expect(try read(taken) == personal)
        // A second rewrite replaces the copy the app made, and makes no third file.
        #expect(try w.rewriteFinal(duration: 65, modelLine: "nemotron", segments: refined) == side)
        // Unless the person has edited that one too.
        try appendInPlace("Mine as well.\n", to: side)
        let third = try w.rewriteFinal(duration: 65, modelLine: "nemotron", segments: refined)
        #expect(third.lastPathComponent == "transcript (refined 3).md")
        #expect(try read(side).hasSuffix("Mine as well.\n"))
    }

    @Test func finding3_aRecordedNameThatIsTakenIsNeverWrittenOver() throws {
        let w = try liveWriter()
        try w.append(start: 1, end: 2, label: "You", text: "First line.")
        // The name is taken in a way a look at the path does not show: a
        // link to a file that is not there yet. Writing "to the free name"
        // would write through it, into the person's file elsewhere.
        let taken = recordedCopy(of: w)
        let elsewhere = w.folderURL.appendingPathComponent("my notes elsewhere.md")
        try FileManager.default.createSymbolicLink(atPath: taken.path, withDestinationPath: elsewhere.path)
        #expect(!FileManager.default.fileExists(atPath: taken.path))
        try appendInPlace("My note.\n", to: w.fileURL)
        let edited = try read(w.fileURL)
        try w.append(start: 10, end: 12, label: "Them", text: "Second line.")
        try w.finalize(duration: 65, modelLine: "m")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: taken.path) == elsewhere.path)
        #expect(!FileManager.default.fileExists(atPath: elsewhere.path))
        #expect(try read(w.fileURL) == edited)
        #expect(w.savedURL.lastPathComponent == "transcript (recorded 2).md")
        #expect(try read(w.savedURL).contains("[00:00:10] Them: Second line."))
    }

    @Test func finding3_aRecordedCopyIsRefinedAndRecappedInPlace() throws {
        let w = try liveWriter()
        try w.append(start: 1, end: 2, label: "You", text: "Live line.")
        try appendInPlace("My note.\n", to: w.fileURL)
        let edited = try read(w.fileURL)
        try w.finalize(duration: 65, modelLine: "m")
        let recorded = recordedCopy(of: w)
        #expect(w.savedURL == recorded)
        let written = try w.rewriteFinal(duration: 65, modelLine: "nemotron",
                                         segments: [.init(start: 1, end: 2, label: "You", text: "Refined line.")])
        #expect(written == recorded)
        #expect(w.setRecap(Self.recap).written == [w.fileURL, recorded])
        #expect(try read(recorded).contains("## Recap\n\nThey agreed."))
        #expect(try read(recorded).contains("[00:00:01] You: Refined line."))
        // The edited original keeps every line of the person's; the recap is added above the transcript.
        #expect(try read(w.fileURL).hasSuffix("[00:00:01] You: Live line.\n\nMy note.\n"))
        #expect(try read(w.fileURL).replacingOccurrences(of: "## Recap\n\n" + Self.recap + "\n\n", with: "") == edited)
        let names = try FileManager.default.contentsOfDirectory(atPath: w.folderURL.path).sorted()
        #expect(names == ["transcript (recorded).md", "transcript.md"])
    }

    // MARK: Review of oio #21, round 2

    /// Point 3: a side file whose filling fails is removed only while its
    /// name still stands for the file the app made.
    @Test func finding3_aFailedSideFileWriteDoesNotDeleteWhatAnEditorPutThere() throws {
        let w = try finishedWriter()
        try appendInPlace("My note.\n", to: w.fileURL)        // so the refinement makes a copy
        let side = w.folderURL.appendingPathComponent("transcript (refined).md")
        struct DiskFull: Error {}
        // The app has created the copy; an editor replaces it; the app's write fails.
        w.willReplace = { destination in
            guard destination == side else { return }
            try "The editor's file.\n".write(to: side, atomically: true, encoding: .utf8)
            throw DiskFull()
        }
        let refined: [MeetingTranscriptWriter.Segment] = [.init(start: 1, end: 2, label: "You", text: "Refined line.")]
        #expect(throws: DiskFull.self) {
            try w.rewriteFinal(duration: 65, modelLine: "nemotron", segments: refined)
        }
        #expect(try read(side) == "The editor's file.\n")
        // Without an editor in the way, the app's own unfinished file is removed.
        try FileManager.default.removeItem(at: side)
        w.willReplace = { destination in
            if destination == side { throw DiskFull() }
        }
        #expect(throws: DiskFull.self) {
            try w.rewriteFinal(duration: 65, modelLine: "nemotron", segments: refined)
        }
        #expect(!FileManager.default.fileExists(atPath: side.path))
    }

    /// Point 5: a replacement keeps the file's permissions and attributes.
    @Test func finding4_aReplacementKeepsTheFilesPermissionsAndAttributes() throws {
        let w = try finishedWriter()
        let path = w.fileURL.path
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let tag = Array("Red".utf8)
        #expect(setxattr(path, "studio.oio.muesli.test-tag", tag, tag.count, 0, 0) == 0)
        let before = try read(w.fileURL)
        func mode(_ url: URL) throws -> Int {
            (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
        }
        // The recap replaces the file.
        #expect(w.setRecap(Self.recap).written == [w.fileURL])
        #expect(try read(w.fileURL) != before)
        #expect(try mode(w.fileURL) == 0o600)
        var value = [UInt8](repeating: 0, count: 16)
        let length = getxattr(path, "studio.oio.muesli.test-tag", &value, value.count, 0, 0)
        #expect(length == tag.count)
        #expect(Array(value.prefix(max(0, length))) == tag)
        // So does the refinement, and a copy next to a closed transcript is closed too.
        let refined: [MeetingTranscriptWriter.Segment] = [.init(start: 1, end: 2, label: "You", text: "Refined line.")]
        #expect(try w.rewriteFinal(duration: 65, modelLine: "nemotron", segments: refined) == w.fileURL)
        #expect(try mode(w.fileURL) == 0o600)
        try appendInPlace("My note.\n", to: w.fileURL)
        let side = try w.rewriteFinal(duration: 65, modelLine: "nemotron", segments: refined)
        #expect(side != w.fileURL)
        #expect(try mode(side) == 0o600)
    }

    /// Point 8: a file that cannot be looked at is a failure, not a missing file.
    @Test func finding8_aFileOutOfReachIsAFailureNotAMissingFile() throws {
        let w = try finishedWriter()
        let folder = w.folderURL.path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        let result = w.setRecap(Self.recap)
        #expect(result.missing.isEmpty)
        #expect(result.failed.map(\.url) == [w.fileURL])
        #expect(result.hasFailures)
        #expect(result.hudMessage == nil)
    }

    /// Point 2: the app writes the file it created, through the descriptor
    /// that created it.
    @Test func finding3_theTranscriptIsCreatedNewAndNeverAdoptedByName() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-edit-safety-tests-\(UUID().uuidString)")
        // Replaced the moment it exists, before the app could open it by
        // name: the app's handle is on the file it made, and the
        // replacement is the user's.
        let w = try MeetingTranscriptWriter(
            folder: dir, date: Date(timeIntervalSince1970: 1_800_000_000), contextTitle: "Budget call",
            didCreate: { url in
                try? "Put here by someone else.\n".write(to: url, atomically: true, encoding: .utf8)
            })
        #expect(w.fileURL.lastPathComponent == "transcript.md")
        try w.append(start: 1, end: 2, label: "You", text: "First line.")
        try w.finalize(duration: 65, modelLine: "m")
        #expect(try read(w.fileURL) == "Put here by someone else.\n")
        #expect(try read(recordedCopy(of: w)).contains("[00:00:01] You: First line."))
    }
}
