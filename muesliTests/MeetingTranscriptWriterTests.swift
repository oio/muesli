//
//  MeetingTranscriptWriterTests.swift
//  muesliTests
//

import Foundation
import Testing
@testable import muesli

struct MeetingTranscriptWriterTests {
    private func makeWriter() throws -> MeetingTranscriptWriter {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-writer-tests-\(UUID().uuidString)")
        var comps = DateComponents()
        (comps.year, comps.month, comps.day, comps.hour, comps.minute) = (2026, 8, 6, 14, 32)
        let date = Calendar.current.date(from: comps)!
        return try MeetingTranscriptWriter(folder: dir, date: date)
    }

    @Test func contextTitleReplacesPlaceholderInStubAndFinalize() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-writer-tests-\(UUID().uuidString)")
        var comps = DateComponents()
        (comps.year, comps.month, comps.day, comps.hour, comps.minute) = (2026, 8, 6, 14, 32)
        let date = Calendar.current.date(from: comps)!
        let w = try MeetingTranscriptWriter(folder: dir, date: date,
                                            contextTitle: "Interview with Alex")
        let stub = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(stub.hasPrefix("# Interview with Alex"))
        #expect(w.folderURL.lastPathComponent == "2026-08-06 14.32 Interview with Alex")
        try w.append(start: 1, end: 2, label: "You", text: "Hi.")
        try w.finalize(duration: 65, modelLine: "m")
        let final = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(final.hasPrefix("# Interview with Alex"))
    }

    @Test func createsStubFileWithHeader() throws {
        let w = try makeWriter()
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(w.fileURL.lastPathComponent == "transcript.md")
        #expect(w.folderURL.lastPathComponent == "2026-08-06 14.32 Meeting")
        #expect(content.contains("# Meeting 2026-08-06 14:32"))
        #expect(content.contains("- Started: 2026-08-06 14:32"))
        #expect(content.contains("## Transcript"))
    }

    @Test func appendWritesTimestampedLine() throws {
        let w = try makeWriter()
        try w.append(start: 4, end: 9, label: "You", text: "Okay, let's start.")
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(content.contains("[00:00:04] You: Okay, let's start."))
    }

    @Test func mergesSameSpeakerWithinGap() throws {
        let w = try makeWriter()
        try w.append(start: 4, end: 9, label: "You", text: "First sentence.")
        try w.append(start: 10, end: 12, label: "You", text: "Second sentence.")   // 1 s gap
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(content.contains("[00:00:04] You: First sentence. Second sentence."))
        #expect(!content.contains("[00:00:10]"))
    }

    @Test func newParagraphOnSpeakerChangeOrLongGap() throws {
        let w = try makeWriter()
        try w.append(start: 4, end: 9, label: "You", text: "Mine.")
        try w.append(start: 10, end: 12, label: "Speaker 1", text: "Theirs.")
        try w.append(start: 30, end: 31, label: "Speaker 1", text: "Later.")       // 18 s gap
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(content.contains("[00:00:04] You: Mine."))
        #expect(content.contains("[00:00:10] Speaker 1: Theirs."))
        #expect(content.contains("[00:00:30] Speaker 1: Later."))
    }

    @Test func finalizeInsertsDurationModelAndSortsSegments() throws {
        let w = try makeWriter()
        try w.append(start: 10, end: 12, label: "Speaker 1", text: "Out of order.")
        try w.append(start: 4, end: 9, label: "You", text: "First actually.")
        try w.finalize(duration: 2820, modelLine: "parakeet · sortformer")
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(content.contains("- Duration: 47m"))
        #expect(content.contains("- Model: parakeet · sortformer"))
        let youIdx = content.range(of: "[00:00:04] You:")!.lowerBound
        let themIdx = content.range(of: "[00:00:10] Speaker 1:")!.lowerBound
        #expect(youIdx < themIdx)                          // sorted at finalize
    }

    @Test func finalizeKeepsPlaceholderTitle() throws {
        let w = try makeWriter()
        try w.append(start: 1, end: 2, label: "You", text: "Hi.")
        try w.finalize(duration: 65, modelLine: "m")
        let content = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(content.hasPrefix("# Meeting 2026-08-06 14:32"))
        #expect(content.contains("- Duration: 1m"))
        #expect(!content.contains("## Summary"))
    }

    @Test func collidingFilenameGetsSuffix() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-writer-tests-\(UUID().uuidString)")
        var comps = DateComponents()
        (comps.year, comps.month, comps.day, comps.hour, comps.minute) = (2026, 8, 6, 14, 32)
        let date = Calendar.current.date(from: comps)!
        let a = try MeetingTranscriptWriter(folder: dir, date: date)
        let b = try MeetingTranscriptWriter(folder: dir, date: date)
        #expect(a.fileURL != b.fileURL)
        #expect(b.fileURL.lastPathComponent == "transcript.md")
        #expect(b.folderURL.lastPathComponent == "2026-08-06 14.32 Meeting (2)")
    }

    @Test func failureMarkerIsWrittenAtOnceAndNeverMerges() throws {
        let w = try makeWriter()
        try w.append(start: 4, end: 9, label: "You", text: "Before.")
        try w.appendFailure(start: 65, end: 93, label: "You")
        try w.append(start: 94, end: 96, label: "You", text: "After.")     // 1 s gap, same label
        let live = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(live.contains("[00:00:04] You: Before.\n\n"))
        #expect(live.contains("[00:01:05] … transcription failed (You, 28 s) …\n\n"))
        #expect(live.contains("[00:01:34] You: After."))
        #expect(w.failureCount == 1)

        try w.finalize(duration: 120, modelLine: "m")
        let final = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(final.contains("[00:01:05] … transcription failed (You, 28 s) …"))
        let marker = final.range(of: "[00:01:05]")!.lowerBound
        #expect(final.range(of: "[00:00:04] You: Before.")!.lowerBound < marker)
        #expect(marker < final.range(of: "[00:01:34] You: After.")!.lowerBound)
    }

    @Test func removedFailureIsGoneAfterFinalizeAndLateLinesSortIntoPlace() throws {
        let w = try makeWriter()
        try w.appendFailure(start: 10, end: 20, label: "Them")
        try w.append(start: 30, end: 32, label: "You", text: "Later line.")
        // Retry at finalize succeeded: marker out, its sentences in.
        w.removeFailure(start: 10, label: "Them")
        try w.append(start: 11, end: 13, label: "Them", text: "Recovered.")
        try w.finalize(duration: 60, modelLine: "m")
        let final = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(!final.contains("transcription failed"))
        #expect(w.failureCount == 0)
        #expect(final.range(of: "[00:00:11] Them: Recovered.")!.lowerBound
                < final.range(of: "[00:00:30] You: Later line.")!.lowerBound)
    }

    @Test func folderNameIsSafeForAnyContextTitle() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-writer-tests-\(UUID().uuidString)")
        var comps = DateComponents()
        (comps.year, comps.month, comps.day, comps.hour, comps.minute) = (2026, 8, 6, 14, 32)
        let date = Calendar.current.date(from: comps)!
        let slashes = try MeetingTranscriptWriter(folder: dir, date: date, contextTitle: "Q3/Q4: plan?")
        #expect(slashes.folderURL.lastPathComponent == "2026-08-06 14.32 Q3-Q4- plan-")
        #expect(slashes.folderURL.deletingLastPathComponent().path == dir.path)
        // The title in the file keeps what the user typed.
        #expect(try String(contentsOf: slashes.fileURL, encoding: .utf8).hasPrefix("# Q3/Q4: plan?"))
        let symbols = try MeetingTranscriptWriter(folder: dir, date: date, contextTitle: "///")
        #expect(symbols.folderURL.lastPathComponent == "2026-08-06 14.32 Meeting")
        #expect(MeetingTranscriptWriter.sanitizedTitle(String(repeating: "a", count: 300), fallback: "Meeting").count == 120)
    }

    @Test func screenshotsPersistAndSeparateSpeechAtTheirTimestamp() throws {
        let w = try makeWriter()
        try w.appendScreenshot(at: 5, relativePath: "screenshots/00.00.05-1.png")
        try w.append(start: 1, end: 4, label: "You", text: "Before.")
        try w.append(start: 6, end: 8, label: "You", text: "After.")
        let incremental = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(incremental.contains("[00:00:05] Screenshot: ![Screenshot](<screenshots/00.00.05-1.png>)"))
        try w.finalize(duration: 9, modelLine: "m")
        let final = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(final.range(of: "Before.")!.lowerBound < final.range(of: "Screenshot:")!.lowerBound)
        #expect(final.range(of: "Screenshot:")!.lowerBound < final.range(of: "After.")!.lowerBound)
    }

    @Test func rewriteFinalReplacesTheTranscriptWithTheNewSegments() throws {
        let w = try makeWriter()
        try w.append(start: 1, end: 2, label: "You", text: "Live line.")
        try w.appendScreenshot(at: 3, relativePath: "screenshots/00.00.03-1.png")
        try w.finalize(duration: 65, modelLine: "parakeet (gateway)")
        w.segments = w.segments.filter { $0.kind == .screenshot }
            + [.init(start: 1, end: 2, label: "You", text: "Refined line.")]
        let written = try w.rewriteFinal(duration: 65, modelLine: "nemotron")
        #expect(written == w.fileURL)
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(md.contains("- Model: nemotron"))
        #expect(md.contains("[00:00:01] You: Refined line."))
        #expect(!md.contains("Live line."))
        #expect(md.contains("Screenshot: ![Screenshot](<screenshots/00.00.03-1.png>)"))
        #expect(!FileManager.default.fileExists(
            atPath: w.folderURL.appendingPathComponent("transcript (refined).md").path))
    }

    @Test func rewriteFinalLeavesAnEditedTranscriptAlone() throws {
        let w = try makeWriter()
        try w.append(start: 1, end: 2, label: "You", text: "Live line.")
        try w.finalize(duration: 65, modelLine: "parakeet (gateway)")
        // The user edits the saved transcript while the refinement runs.
        try "# My notes\n".write(to: w.fileURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: w.fileURL.path)
        w.segments = [.init(start: 1, end: 2, label: "You", text: "Refined line.")]
        let written = try w.rewriteFinal(duration: 65, modelLine: "nemotron")
        #expect(written.lastPathComponent == "transcript (refined).md")
        #expect(try String(contentsOf: w.fileURL, encoding: .utf8) == "# My notes\n")
        #expect(try String(contentsOf: written, encoding: .utf8).contains("You: Refined line."))
    }

    // MARK: Recap

    private static let recap = "They agreed.\n\n### Action items\n\n**You**\n- [ ] Send it"

    private func finishedWriter(project: String? = nil) throws -> MeetingTranscriptWriter {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-writer-tests-\(UUID().uuidString)")
        let w = try MeetingTranscriptWriter(folder: dir, date: Date(timeIntervalSince1970: 1_800_000_000),
                                            contextTitle: "Budget call", project: project)
        try w.append(start: 1, end: 2, label: "You", text: "Live line.")
        try w.appendScreenshot(at: 3, relativePath: "screenshots/00.00.03-1.png")
        try w.appendFailure(start: 10, end: 20, label: "Them")
        try w.append(start: 30, end: 32, label: "Them", text: "Their line.")
        try w.finalize(duration: 65, modelLine: "parakeet (gateway)")
        return w
    }

    @Test func recapGoesBetweenTheHeaderListAndTheTranscript() throws {
        let w = try finishedWriter(project: "alpha")
        let before = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(w.setRecap(Self.recap + "\n\n").written == [w.fileURL])
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        let parts = before.components(separatedBy: "## Transcript")
        #expect(parts.count == 2)
        #expect(parts[0].hasSuffix("- Model: parakeet (gateway)\n\n"))
        // Nothing else moved: header, then the section, then the transcript as it was.
        #expect(md == parts[0] + "## Recap\n\n" + Self.recap + "\n\n## Transcript" + parts[1])
        #expect(md.contains("- Project: alpha\n"))
        #expect(w.recap == Self.recap)
    }

    @Test func settingARecapAgainNeverMakesTwoSections() throws {
        let w = try finishedWriter()
        w.setRecap(Self.recap)
        let once = try String(contentsOf: w.fileURL, encoding: .utf8)
        w.setRecap(Self.recap)
        #expect(try String(contentsOf: w.fileURL, encoding: .utf8) == once)
        w.setRecap("Another one.")
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(md.components(separatedBy: "## Recap").count == 2)
        #expect(md.contains("## Recap\n\nAnother one.\n\n## Transcript\n\n[00:00:01] You: Live line."))
        #expect(!md.contains("They agreed."))
        // No temp file is left next to it.
        let names = try FileManager.default.contentsOfDirectory(atPath: w.folderURL.path)
        #expect(names.filter { $0.hasSuffix(".tmp") }.isEmpty)
    }

    @Test func insertingARecapIsIdempotentAndReplacesTheAppsOwnSection() throws {
        let plain = "# T\n- Started: x\n- Model: m\n\n## Transcript\n\n[00:00:01] You: Hi.\n"
        let once = try #require(MeetingTranscriptWriter.insertingRecap("R1", into: plain))
        #expect(once == "# T\n- Started: x\n- Model: m\n\n## Recap\n\nR1\n\n## Transcript\n\n[00:00:01] You: Hi.\n")
        #expect(MeetingTranscriptWriter.insertingRecap("R1", into: once, replacing: "R1") == once)
        let old = "# T\n- Started: x\n\n## Recap\n\nold\n\n### Topics\n- a\n\n\n## Transcript\n\nbody\n"
        #expect(MeetingTranscriptWriter.insertingRecap("R2", into: old, replacing: "old\n\n### Topics\n- a")
                == "# T\n- Started: x\n\n## Recap\n\nR2\n\n## Transcript\n\nbody\n")
        // A section the app does not know as its own is never replaced.
        #expect(MeetingTranscriptWriter.insertingRecap("R2", into: old) == nil)
        // Only the lines the app wrote are replaced; the rest of the section stays.
        #expect(MeetingTranscriptWriter.insertingRecap("R2", into: old, replacing: "old")
                == "# T\n- Started: x\n\n## Recap\n\nR2\n\n### Topics\n- a\n\n\n## Transcript\n\nbody\n")
        #expect(MeetingTranscriptWriter.insertingRecap("R2", into: old, replacing: "something else") == nil)
    }

    @Test func aRecapHeadingOfTheUsersAfterTheTranscriptIsNeverTouched() throws {
        let notes = "\n## Recap\n\nMy own recap, written by hand.\n- with a list\n\n## Next steps\n\nCall Alex.\n"
        let plain = "# T\n- Started: x\n\n## Transcript\n\n[00:00:01] You: Hi.\n" + notes
        let once = try #require(MeetingTranscriptWriter.insertingRecap("R1", into: plain))
        #expect(once == "# T\n- Started: x\n\n## Recap\n\nR1\n\n## Transcript\n\n[00:00:01] You: Hi.\n" + notes)
        // Again, and with another recap: the app's section changes, the user's stays.
        #expect(MeetingTranscriptWriter.insertingRecap("R1", into: once, replacing: "R1") == once)
        let twice = MeetingTranscriptWriter.insertingRecap("R2", into: once, replacing: "R1")
        #expect(twice == "# T\n- Started: x\n\n## Recap\n\nR2\n\n## Transcript\n\n[00:00:01] You: Hi.\n" + notes)
    }

    @Test func aSectionTheUserPutBetweenRecapAndTranscriptStays() {
        let edited = "# T\n- Started: x\n\n## Recap\n\nold\n\n## My notes\n\nKeep me.\n\n## Transcript\n\nbody\n"
        #expect(MeetingTranscriptWriter.insertingRecap("R2", into: edited, replacing: "old")
                == "# T\n- Started: x\n\n## Recap\n\nR2\n\n## My notes\n\nKeep me.\n\n## Transcript\n\nbody\n")
        // What the user wrote under the app's recap, in its section, stays too.
        let added = "# T\n\n## Recap\n\nold\n\nAlso: mine.\n\n## Transcript\n\nbody\n"
        #expect(MeetingTranscriptWriter.insertingRecap("R2", into: added, replacing: "old")
                == "# T\n\n## Recap\n\nR2\n\nAlso: mine.\n\n## Transcript\n\nbody\n")
    }

    @Test func withoutTheTranscriptHeadingNothingIsRemoved() throws {
        // The user rewrote the file, and has a recap of their own in it:
        // the file gets nothing.
        let own = "# My notes\n- a\n- b\ntext\n\n## Recap\n\nMine.\n\n## More\n\nlast\n"
        #expect(MeetingTranscriptWriter.insertingRecap("R", into: own) == nil)
        #expect(MeetingTranscriptWriter.insertingRecap("R", into: "# My notes\n\n## Recap\n\nMine.\n") == nil)
        // Without one, the recap goes under the header and every line stays.
        let notes = "# My notes\n- a\n- b\ntext\n\n## More\n\nlast\n"
        let once = try #require(MeetingTranscriptWriter.insertingRecap("R", into: notes))
        #expect(once == "# My notes\n- a\n- b\n\n## Recap\n\nR\n\ntext\n\n## More\n\nlast\n")
        #expect(MeetingTranscriptWriter.insertingRecap("R", into: once, replacing: "R") == once)
        // The app's own recap there can be replaced; the text under it stays.
        #expect(MeetingTranscriptWriter.insertingRecap("R2", into: once, replacing: "R")
                == "# My notes\n- a\n- b\n\n## Recap\n\nR2\n\ntext\n\n## More\n\nlast\n")
    }

    @Test func aFileWithoutTheTranscriptHeadingGetsTheRecapAfterItsHeader() throws {
        #expect(MeetingTranscriptWriter.insertingRecap("R", into: "# My notes\n- a\n- b\ntext\n")
                == "# My notes\n- a\n- b\n\n## Recap\n\nR\n\ntext\n")
        #expect(MeetingTranscriptWriter.insertingRecap("R", into: "# My notes\n")
                == "# My notes\n\n## Recap\n\nR\n")
        #expect(MeetingTranscriptWriter.insertingRecap("R", into: "just text")
                == "## Recap\n\nR\n\njust text")
        let again = try #require(MeetingTranscriptWriter.insertingRecap("R", into: "# My notes\n"))
        #expect(MeetingTranscriptWriter.insertingRecap("R", into: again, replacing: "R") == again)
    }

    @Test func headingsInsideARecapCannotEndItsSection() throws {
        let body = MeetingTranscriptWriter.recapBody("\n# Big\n## Transcript\n### Fine\ntext\r\n")
        #expect(body == "### Big\n### Transcript\n### Fine\ntext")
        let md = try #require(MeetingTranscriptWriter.insertingRecap(body, into: "# T\n\n## Transcript\n\nbody\n"))
        #expect(md.components(separatedBy: "\n## Transcript").count == 2)
        #expect(MeetingTranscriptWriter.insertingRecap(body, into: md, replacing: body) == md)
    }
    @Test func aBlankRecapWritesNothing() throws {
        let w = try finishedWriter()
        let before = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(w.setRecap(" \n ") == .init())
        #expect(try String(contentsOf: w.fileURL, encoding: .utf8) == before)
        #expect(w.recap == nil)
    }

    @Test func settingTheRecapLeavesTheUsersOwnRecapNotesInTheFile() throws {
        let w = try finishedWriter()
        let notes = "\n## Recap\n\nMy own notes at the bottom.\n"
        let edited = try String(contentsOf: w.fileURL, encoding: .utf8) + notes
        try edited.write(to: w.fileURL, atomically: true, encoding: .utf8)
        w.setRecap(Self.recap)
        w.setRecap(Self.recap)
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(md.hasSuffix("[00:00:30] Them: Their line.\n" + notes))
        #expect(md.contains("## Recap\n\nThey agreed."))
        #expect(md.components(separatedBy: "## Recap").count == 3)
    }

    @Test func recapKeepsWhatTheUserChangedInTheTranscript() throws {
        let w = try finishedWriter()
        let edited = try String(contentsOf: w.fileURL, encoding: .utf8)
            .replacingOccurrences(of: "Live line.", with: "My corrected line.") + "\nMy own notes.\n"
        try edited.write(to: w.fileURL, atomically: true, encoding: .utf8)
        w.setRecap(Self.recap)
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(md.contains("## Recap\n\nThey agreed."))
        #expect(md.contains("You: My corrected line."))
        #expect(md.hasSuffix("\nMy own notes.\n"))
    }

    @Test func aRewriteAfterTheRecapKeepsIt() throws {
        let w = try finishedWriter()
        w.setRecap(Self.recap)
        w.segments = [.init(start: 1, end: 2, label: "You", text: "Refined line.")]
        // The recap's own write does not count as an edit by the user.
        #expect(try w.rewriteFinal(duration: 65, modelLine: "nemotron") == w.fileURL)
        let md = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(md.contains("- Model: nemotron\n\n## Recap\n\nThey agreed."))
        #expect(md.contains("- [ ] Send it\n\n## Transcript\n\n[00:00:01] You: Refined line."))
        #expect(md.components(separatedBy: "## Recap").count == 2)
    }

    @Test func recapAlsoGoesIntoTheRefinedCopy() throws {
        let w = try finishedWriter()
        try "# My notes\n".write(to: w.fileURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: w.fileURL.path)
        w.segments = [.init(start: 1, end: 2, label: "You", text: "Refined line.")]
        let side = try w.rewriteFinal(duration: 65, modelLine: "nemotron")
        #expect(w.setRecap(Self.recap).written == [w.fileURL, side])
        #expect(try String(contentsOf: w.fileURL, encoding: .utf8)
                == "# My notes\n\n## Recap\n\n" + Self.recap + "\n")
        #expect(try String(contentsOf: side, encoding: .utf8)
            .contains("## Recap\n\n" + Self.recap + "\n\n## Transcript\n\n[00:00:01] You: Refined line."))
    }

    @Test func aTranscriptThatWasMovedAwayIsNotMadeAgain() throws {
        let w = try finishedWriter()
        try FileManager.default.removeItem(at: w.fileURL)
        let result = w.setRecap(Self.recap)
        #expect(result.written.isEmpty)
        #expect(result.missing == [w.fileURL])
        #expect(!FileManager.default.fileExists(atPath: w.fileURL.path))
    }

    @Test func recapSourceIsTheSpeechOnly() throws {
        let w = try finishedWriter()
        #expect(w.recapSource() == "[00:00:01] You: Live line.\n\n[00:00:30] Them: Their line.\n")
        #expect(w.title == "Budget call")
    }

    @Test func hmsFormatting() {
        #expect(MeetingTranscriptWriter.hms(4) == "00:00:04")
        #expect(MeetingTranscriptWriter.hms(3_725) == "01:02:05")
    }
}
