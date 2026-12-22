//
//  MeetingTranscriptWriter.swift
//  muesli
//
//  Crash-safe incremental markdown for meeting transcripts. The file on disk
//  is always valid: a header stub is written at start, committed segments are
//  appended (merging consecutive same-speaker segments within a 3 s gap by
//  rewriting the open tail paragraph), and finalize atomically rewrites the
//  whole file (temp + rename) with duration, model line and time-sorted
//  entries. A meeting that was given a project has a `- Project:` line under
//  `- Started:`, in the stub and in the final file.
//
//  The transcript is a timeline of entries on the meeting clock. Speech is
//  one kind; a chunk the gateway could not transcribe is another (a marker
//  line that never merges into a paragraph); a screenshot is a third (a
//  Markdown image line with a path relative to the transcript). A new kind of
//  timestamped entry is one more `Segment.Kind` case and one more branch in
//  `renderEntry`.
//
//  A finished transcript can get a recap (`setRecap`): a `## Recap` section
//  between the header list and `## Transcript`. It is put into the file as
//  it is on disk, so an edit by the user stays; only a recap the app wrote
//  itself, and that is still as it wrote it, is ever replaced.
//
//  What a person typed into the file is never thrown away. The writer
//  remembers what each file looked like after its own last write (identity,
//  size and modification date, `FileStamp`) and looks again before the next
//  one. The stamp is taken from the file the app itself wrote (its open
//  descriptor, or its temp file before the rename), never from the path
//  afterwards: whatever is at the path later and is not that file, as it
//  was, is an edit. A file that changed is the user's from then on: nothing
//  more is written into it, and the app's version goes into a file next to
//  it (`transcript (recorded).md` during and at the end of the recording,
//  `transcript (refined).md` for the refinement). Such a file is always
//  created new (`O_EXCL`); a name that is taken gets a number
//  (`transcript (refined 2).md`), so a file the app did not make in this
//  run is never replaced.
//
//  One limit remains: a save that lands in the instant between the last
//  look at a file and the rename over it is lost, and so is a save in
//  place that lands while the app is writing through its own handle.
//
//  Layout (as in ora): every meeting has its own folder,
//  `<meetings folder>/yyyy-MM-dd HH.mm <title>/`, holding `transcript.md`,
//  the audio (`transcript.wav` while recording, `transcript.m4a` after) and
//  `screenshots/hh.mm.ss-N.png`.
//

import Foundation

nonisolated final class MeetingTranscriptWriter {
    struct Segment: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            case speech
            /// A chunk that could not be transcribed; `text` is empty.
            case failed
            /// A screenshot taken by the hotkey; `text` is the path relative
            /// to the meeting folder (`screenshots/…png`), `label` is empty.
            case screenshot
        }

        var start: Double
        var end: Double
        var label: String
        var text: String
        var kind: Kind = .speech
    }

    /// What a file looked like right after the app wrote it. A save by an
    /// editor changes at least one of the three: a save by replacement is
    /// another file, a save in place moves the modification date.
    struct FileStamp: Equatable, Sendable {
        let file: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(_ info: stat) {
            file = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modifiedSeconds = Int(info.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int(info.st_mtimespec.tv_nsec)
        }
    }

    /// The file already changed, or changed while the new version was being
    /// prepared: nothing was written.
    struct WriteConflict: Error {}

    /// What `setRecap` did, file by file.
    struct RecapWrite: Equatable, Sendable {
        struct Failure: Equatable, Sendable {
            let url: URL
            /// What went wrong, as it follows the file's name in the log:
            /// "could not be written (…)", "could not be read (…)".
            let reason: String
        }
        /// These hold the recap now.
        var written: [URL] = []
        /// These have a `## Recap` the app did not write, or one of the
        /// app's that was edited since: left alone.
        var occupied: [URL] = []
        /// These were saved by someone else at every try: left alone.
        var conflicted: [URL] = []
        /// Moved or deleted since they were saved: not made again.
        var missing: [URL] = []
        /// The file is there but could not be read, or the write failed;
        /// the file is as it was.
        var failed: [Failure] = []

        /// Some file that should have got the recap did not, for a reason
        /// that is not the user's choice.
        var hasFailures: Bool { !failed.isEmpty || !conflicted.isEmpty }

        /// One line for the log: which file got the recap and which did not.
        var summary: String {
            func names(_ urls: [URL]) -> String {
                urls.map(\.lastPathComponent).joined(separator: ", ")
            }
            var parts = [written.isEmpty ? "no recap written" : "recap written to \(names(written))"]
            if !occupied.isEmpty { parts.append("\(names(occupied)) has a recap of the user's, left alone") }
            if !conflicted.isEmpty { parts.append("\(names(conflicted)) kept being saved, left alone") }
            if !missing.isEmpty { parts.append("\(names(missing)) is not where it was saved") }
            for failure in failed {
                parts.append("\(failure.url.lastPathComponent) \(failure.reason)")
            }
            return parts.joined(separator: "; ")
        }

        /// What the HUD says: nothing when no file got the recap, and which
        /// files did when another one that is there did not.
        var hudMessage: String? {
            guard !written.isEmpty else { return nil }
            let others = occupied.count + conflicted.count + failed.count
            // The difference first: the HUD is one short line, cut at the end.
            // The log line (`summary`) has the names.
            return others == 0
                ? "recap added ✓"
                : "partial recap: \(written.count) of \(written.count + others) files"
        }
    }

    /// `<meeting folder>/transcript.md`.
    let fileURL: URL
    /// The file this meeting's transcript is written to: `fileURL`, unless
    /// the user edited that during the recording; then a file next to it
    /// (`transcript (recorded).md`).
    private(set) var savedURL: URL
    /// The meeting's own folder: transcript, audio and screenshots live here.
    var folderURL: URL { fileURL.deletingLastPathComponent() }
    /// In-memory mirror of everything appended. Internal setter on purpose:
    /// MeetingSession rewrites "Speaker N" labels to "Them" at finalize when
    /// only one remote speaker was ever seen.
    var segments: [Segment] = []

    private let mergeGap = 3.0
    private let startedLine: String
    /// The meeting's project (start prompt), nil when none was given.
    let project: String?
    private let placeholderTitle: String
    private var handle: FileHandle
    /// Byte offset where the currently-open paragraph begins (for tail rewrite).
    private var openParagraphOffset: UInt64
    private var openParagraph: (start: Double, end: Double, label: String, texts: [String])?
    /// Screenshots taken so far in this meeting; the next one's number.
    private var screenshotSequence = 0
    /// The live file as the app's last write left it. Checked before every
    /// write of the recording.
    private var liveStamp: FileStamp?
    /// The saved transcript as `finalize` (or a later write of the app's)
    /// left it, so a later rewrite (the Nemotron refinement) can tell
    /// whether the user has edited the file in the meantime.
    private var finalizedStamp: FileStamp?
    /// The recap above the transcript, once one was made (`setRecap`); a
    /// later rewrite keeps it.
    private(set) var recap: String?
    /// The recap the app put into each file, exactly as written. Only a
    /// section that still reads like this is the app's to replace.
    private var recapWritten: [URL: String] = [:]
    /// Called with the destination when a new version of a file is ready,
    /// right before the last look at the file and the replacement; for a
    /// new side file, right after it was created and before it is filled.
    /// For tests: a save by an editor at the worst moment, or a disk error.
    var willReplace: ((URL) throws -> Void)?
    /// Called with the file right after the app wrote it (through its
    /// handle, by a rename, or as a new side file). For tests: an editor
    /// that saves in that instant.
    var didWrite: ((URL) -> Void)?
    /// How often `setRecap` reads a file again when it was saved under it.
    static let recapAttempts = 3
    /// `rewriteFinal` wrote `transcript (refined).md` (the user had edited
    /// the transcript): a recap goes into that file too.
    private var refinedCopyURL: URL?
    /// The refined copy as the app's last write left it.
    private var refinedStamp: FileStamp?

    static let recapHeading = "## Recap"
    static let transcriptHeading = "## Transcript"
    /// The meeting's title, as in the first line of the file.
    var title: String { placeholderTitle }

    /// `contextTitle` is the user's pre-meeting context line ("Interview with
    /// Alex"); it becomes the placeholder title and the folder's name, so
    /// even a crashed meeting is titled usefully. `folder` is the meetings
    /// folder; the meeting gets its own folder inside it. `project` goes
    /// into the header as a `- Project:` line (none when nil or blank); the
    /// folder's name does not change with it.
    /// `didCreate` is for tests: called with the transcript right after it
    /// was created, as an editor or a folder automation could step in.
    init(folder: URL, date: Date, contextTitle: String? = nil, project: String? = nil,
         didCreate: ((URL) -> Void)? = nil) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH.mm"
        let base = "\(df.string(from: date)) \(Self.sanitizedTitle(contextTitle ?? "Meeting", fallback: "Meeting"))"
        let directory = Self.availableFolder(parent: folder, base: base)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        let tf = DateFormatter()
        tf.dateFormat = "yyyy-MM-dd HH:mm"
        let trimmedContext = contextTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        placeholderTitle = trimmedContext.flatMap { $0.isEmpty ? nil : $0 }
            ?? "Meeting \(tf.string(from: date))"
        startedLine = "- Started: \(tf.string(from: date))"
        // One line whatever was passed in: a line break would end the header.
        let cleanProject = ProjectNames.clean(project ?? "")
        self.project = cleanProject.isEmpty ? nil : cleanProject

        let projectHeader = cleanProject.isEmpty ? "" : "- Project: \(cleanProject)\n"
        let stub = "# \(placeholderTitle)\n\(startedLine)\n\(projectHeader)\n## Transcript\n\n"
        // Created exclusively, and written through the descriptor that
        // created it from then on: the app never opens by name a file that
        // someone may have put there in between. The folder is new, so the
        // name is free; if it is not, the numbering of the side files applies.
        let made = try Self.createExclusive(stub, in: directory, kind: "recorded", orOriginal: true,
                                            didWrite: didCreate)
        fileURL = made.url
        savedURL = made.url
        handle = made.handle
        openParagraphOffset = try handle.seekToEnd()
        liveStamp = made.stamp
    }

    func append(start: Double, end: Double, label: String, text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try leaveAnEditedLiveFileAlone()
        segments.append(Segment(start: start, end: end, label: label, text: trimmed))

        if var open = openParagraph, open.label == label, start - open.end <= mergeGap {
            open.texts.append(trimmed)
            open.end = end
            openParagraph = open
        } else {
            if openParagraph != nil {
                // Close the previous paragraph; the next one starts after it.
                openParagraphOffset = try handle.seekToEnd()
            }
            openParagraph = (start: start, end: end, label: label, texts: [trimmed])
        }
        try rewriteOpenParagraph()
    }

    /// Mark a stretch of one channel as not transcribed. Written to disk at
    /// once so a crash still shows where the gap is (the audio covers it).
    func appendFailure(start: Double, end: Double, label: String) throws {
        let segment = Segment(start: start, end: end, label: label, text: "", kind: .failed)
        try leaveAnEditedLiveFileAlone()
        segments.append(segment)
        // Close whatever paragraph is open: a marker never merges.
        openParagraphOffset = try handle.seekToEnd()
        openParagraph = nil
        try handle.write(contentsOf: (Self.renderEntry(segment) + "\n\n").data(using: .utf8)!)
        try handle.synchronize()
        openParagraphOffset = try handle.seekToEnd()
        liveFileWritten()
    }

    /// `<meeting folder>/screenshots`. Created with the first screenshot.
    var screenshotsFolderURL: URL {
        folderURL.appendingPathComponent("screenshots", isDirectory: true)
    }

    /// Pick the PNG path for a screenshot taken at `clock` seconds on the
    /// meeting clock: `screenshots/hh.mm.ss-N.png`, N counting the meeting's
    /// screenshots from 1 (so two in the same second cannot collide). Creates
    /// the screenshots folder. Returns the file URL and its path relative to
    /// the meeting folder.
    func reserveScreenshotURL(at clock: Double) throws -> (url: URL, relativePath: String) {
        let folder = screenshotsFolderURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = Self.hms(clock).replacingOccurrences(of: ":", with: ".")
        var name: String
        repeat {
            screenshotSequence += 1
            name = "\(base)-\(screenshotSequence).png"
        } while FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
        return (folder.appendingPathComponent(name), "\(folder.lastPathComponent)/\(name)")
    }

    /// Add a screenshot entry at `clock`. Written at once, like a failure
    /// marker, so a crash still shows where it was taken.
    func appendScreenshot(at clock: Double, relativePath: String) throws {
        let segment = Segment(start: clock, end: clock, label: "", text: relativePath,
                              kind: .screenshot)
        try leaveAnEditedLiveFileAlone()
        segments.append(segment)
        openParagraphOffset = try handle.seekToEnd()
        openParagraph = nil
        try handle.write(contentsOf: (Self.renderEntry(segment) + "\n\n").data(using: .utf8)!)
        try handle.synchronize()
        openParagraphOffset = try handle.seekToEnd()
        liveFileWritten()
    }

    /// A meeting title as a folder name: path-hostile characters become `-`;
    /// a title with nothing readable left falls back.
    static func sanitizedTitle(_ title: String, fallback: String) -> String {
        let hostile = CharacterSet(charactersIn: "/\\:|?*\"<>").union(.controlCharacters)
        let cleaned = title.unicodeScalars
            .map { hostile.contains($0) ? "-" : String($0) }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let meaningful = cleaned.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        return meaningful ? String(cleaned.prefix(120)) : fallback
    }

    private static func availableFolder(parent: URL, base: String) -> URL {
        var candidate = parent.appendingPathComponent(base, isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = parent.appendingPathComponent("\(base) (\(suffix))", isDirectory: true)
            suffix += 1
        }
        return candidate
    }

    var screenshotCount: Int { segments.count { $0.kind == .screenshot } }

    /// Drop a failure marker once its chunk was transcribed after all. Only
    /// the in-memory timeline changes; `finalize` rewrites the file.
    func removeFailure(start: Double, label: String) {
        guard let index = segments.firstIndex(where: {
            $0.kind == .failed && $0.start == start && $0.label == label
        }) else { return }
        segments.remove(at: index)
    }

    var failureCount: Int { segments.count { $0.kind == .failed } }

    /// The live file changed since the app last wrote it (an editor saved
    /// it, or it was moved away): it is the user's now. The recording goes
    /// on in a file next to it, which starts with everything so far, so a
    /// crash still leaves the whole transcript.
    private func leaveAnEditedLiveFileAlone() throws {
        guard Self.stamp(savedURL) != liveStamp else { return }
        try? handle.close()
        var md = "# \(placeholderTitle)\n\(startedLine)\n\(projectLine)\n## Transcript\n\n"
        let soFar = Self.renderParagraphs(segments.sorted { $0.start < $1.start }, mergeGap: mergeGap)
        if !soFar.isEmpty { md += soFar + "\n" }
        let side = try createSideFile(md, kind: "recorded", orOriginal: true)
        handle = side.handle
        openParagraphOffset = try handle.seekToEnd()
        openParagraph = nil
        savedURL = side.url
        liveStamp = side.stamp
    }

    /// The app wrote the live file through its handle. What it looks like
    /// now is read from that handle: the path may already name another
    /// file (an editor saved by replacement during the write), and that one
    /// must not be taken for the app's.
    private func liveFileWritten() {
        didWrite?(savedURL)
        liveStamp = Self.stamp(descriptor: handle.fileDescriptor)
    }

    /// Make a new file next to the transcript and write `md` into it; see
    /// `createExclusive`. It gets the permissions of `transcript.md` when
    /// that is there (a transcript the person closed to others stays so).
    private func createSideFile(_ md: String, kind: String, orOriginal: Bool = false) throws
        -> (url: URL, handle: FileHandle, stamp: FileStamp?) {
        var info = stat()
        let mode = lstat(fileURL.path, &info) == 0 ? info.st_mode & 0o777 : 0o644
        return try Self.createExclusive(md, in: folderURL, kind: kind, orOriginal: orOriginal, mode: mode,
                                        willFill: willReplace, didWrite: didWrite)
    }

    /// Make a new file in `folder` and write `md` into it:
    /// `transcript (<kind>).md`, or with a number (`transcript (<kind> 2).md`)
    /// when that name is taken. The file is created exclusively, so one that
    /// is there already, whoever made it (also a link that points nowhere),
    /// is never written over. With `orOriginal`, `transcript.md` itself is
    /// tried first. Returns the open handle, positioned after `md`, and the
    /// file's stamp. If filling the file fails, it is removed again, but
    /// only while the name still stands for the file made here: something
    /// an editor put in its place meanwhile is not the app's to delete.
    private static func createExclusive(
        _ md: String, in folder: URL, kind: String, orOriginal: Bool, mode: mode_t = 0o644,
        willFill: ((URL) throws -> Void)? = nil, didWrite: ((URL) -> Void)? = nil
    ) throws -> (url: URL, handle: FileHandle, stamp: FileStamp?) {
        var candidates = orOriginal ? [folder.appendingPathComponent("transcript.md")] : []
        candidates += (1...99).map { number in
            folder.appendingPathComponent("transcript (\(kind)\(number == 1 ? "" : " \(number)")).md")
        }
        for url in candidates {
            let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, mode)
            if descriptor < 0 {
                if errno == EEXIST { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            do {
                try willFill?(url)
                try handle.write(contentsOf: md.data(using: .utf8)!)
                try handle.synchronize()
            } catch {
                if let mine = stamp(descriptor: descriptor), stamp(url)?.file == mine.file {
                    try? FileManager.default.removeItem(at: url)
                }
                try? handle.close()
                throw error
            }
            didWrite?(url)
            return (url, handle, stamp(descriptor: descriptor))
        }
        throw POSIXError(.EEXIST)
    }

    /// Close the incremental file and atomically replace it with the final
    /// transcript. A live file the user edited during the recording is not
    /// replaced: the final transcript then goes into a file next to it
    /// (`savedURL` says which).
    func finalize(duration: TimeInterval, modelLine: String) throws {
        try? handle.close()
        let md = rendered(duration: duration, modelLine: modelLine)
        var inPlace = false
        if let liveStamp, Self.stamp(savedURL) == liveStamp {
            do {
                finalizedStamp = try write(md, to: savedURL, expecting: liveStamp)
                inPlace = true
            } catch is WriteConflict {
                // Saved by an editor this very moment: the user's too.
            }
        }
        if !inPlace {
            let side = try createSideFile(md, kind: "recorded", orOriginal: true)
            try? side.handle.close()
            savedURL = side.url
            finalizedStamp = side.stamp
        }
        liveStamp = finalizedStamp
        if let recap { recapWritten[savedURL] = recap }
    }

    /// Write the transcript again after `finalize`, with the segments as they
    /// are now (the Nemotron refinement replaced them). If the file was
    /// edited since `finalize` wrote it, the edit is left alone and the new
    /// version goes to a new file next to it, `transcript (refined).md`
    /// (replaced by a later call only while it is still as the app wrote
    /// it). Returns the file written.
    @discardableResult
    func rewriteFinal(duration: TimeInterval, modelLine: String) throws -> URL {
        let md = rendered(duration: duration, modelLine: modelLine)
        if let finalizedStamp, Self.stamp(savedURL) == finalizedStamp {
            do {
                self.finalizedStamp = try write(md, to: savedURL, expecting: finalizedStamp)
                if let recap { recapWritten[savedURL] = recap }
                return savedURL
            } catch is WriteConflict {
                // Saved by an editor this very moment: an edit like any other.
            }
        }
        if let refinedCopyURL, let refinedStamp, Self.stamp(refinedCopyURL) == refinedStamp {
            do {
                self.refinedStamp = try write(md, to: refinedCopyURL, expecting: refinedStamp)
                if let recap { recapWritten[refinedCopyURL] = recap }
                return refinedCopyURL
            } catch is WriteConflict {
                // The copy is the user's now as well: make another.
            }
        }
        let side = try createSideFile(md, kind: "refined")
        try? side.handle.close()
        refinedCopyURL = side.url
        refinedStamp = side.stamp
        if let recap { recapWritten[side.url] = recap }
        return side.url
    }

    /// `rewriteFinal` with new segments (the refinement's). They count only
    /// once they are on disk: if the write fails, the segments are the
    /// previous ones again, so the recap is made from the transcript that
    /// is saved and not from one that never was.
    @discardableResult
    func rewriteFinal(duration: TimeInterval, modelLine: String, segments new: [Segment]) throws -> URL {
        let previous = segments
        segments = new
        do {
            return try rewriteFinal(duration: duration, modelLine: modelLine)
        } catch {
            segments = previous
            throw error
        }
    }

    /// `- Project: <name>` and its line break, or nothing.
    private var projectLine: String {
        project.map { "- Project: \($0)\n" } ?? ""
    }

    private func rendered(duration: TimeInterval, modelLine: String) -> String {
        var md = "# \(placeholderTitle)\n"
        md += "\(startedLine)\n"
        md += projectLine
        md += "- Duration: \(Self.durationText(duration))\n"
        md += "- Model: \(modelLine)\n\n"
        md += "## Transcript\n\n"
        md += Self.renderParagraphs(segments.sorted { $0.start < $1.start }, mergeGap: mergeGap)
        return recap.flatMap { Self.insertingRecap($0, into: md) } ?? md
    }

    // MARK: - Recap

    /// What was said, for the recap: the speech paragraphs as in the file,
    /// without screenshots and failure markers.
    func recapSource() -> String {
        Self.renderParagraphs(segments.filter { $0.kind == .speech }.sorted { $0.start < $1.start },
                              mergeGap: mergeGap)
    }

    /// Put `markdown` at the top of the finished transcript, as a `## Recap`
    /// section before `## Transcript`. The section goes into each file as
    /// it is on disk now, so what the user changed in it stays; each file is
    /// replaced atomically. It goes into `transcript.md`, into the recorded
    /// copy when the recording ended in one, and into
    /// `transcript (refined).md` when the refinement wrote one.
    ///
    /// Only a recap the app wrote into that file, and that still reads as
    /// it wrote it, is replaced. A file with any other `## Recap` section in
    /// that place (the user's own, or the app's after an edit) gets nothing:
    /// see `insertingRecap`. A file that is saved by someone else between
    /// the read and the replacement is read and merged again, up to
    /// `recapAttempts` times, and then left alone. One file failing does not
    /// stop the others; the result says what happened to each. A blank
    /// recap writes nothing.
    @discardableResult
    func setRecap(_ markdown: String) -> RecapWrite {
        var result = RecapWrite()
        let body = Self.recapBody(markdown)
        guard !body.isEmpty else { return result }
        var targets = [fileURL]
        for url in [savedURL, refinedCopyURL].compactMap({ $0 }) where !targets.contains(url) {
            targets.append(url)
        }
        for url in targets {
            for attempt in 1...Self.recapAttempts {
                // A transcript the user moved or deleted is not made again.
                let before: FileStamp
                do {
                    guard let found = try Self.lookUp(url) else {
                        result.missing.append(url)
                        break
                    }
                    before = found
                } catch {
                    // There, as far as anyone can tell, but out of reach.
                    result.failed.append(.init(
                        url: url, reason: "could not be read (\(error.localizedDescription))"))
                    break
                }
                // One that is there and cannot be read is a failure, not a
                // missing file.
                let current: String
                do {
                    guard let text = String(data: try Data(contentsOf: url), encoding: .utf8) else {
                        result.failed.append(.init(url: url, reason: "could not be read (not UTF-8 text)"))
                        break
                    }
                    current = text
                } catch {
                    var gone = false
                    do { gone = try Self.lookUp(url) == nil } catch {}
                    if gone {
                        result.missing.append(url)
                    } else {
                        result.failed.append(.init(
                            url: url, reason: "could not be read (\(error.localizedDescription))"))
                    }
                    break
                }
                guard let updated = Self.insertingRecap(body, into: current,
                                                        replacing: recapWritten[url]) else {
                    result.occupied.append(url)
                    break
                }
                do {
                    if updated != current {
                        let after = try write(updated, to: url, expecting: before)
                        // The recap's own write is not an edit by the user.
                        if url == savedURL, finalizedStamp == before { finalizedStamp = after }
                        if url == refinedCopyURL, refinedStamp == before { refinedStamp = after }
                    }
                    recapWritten[url] = body
                    result.written.append(url)
                    break
                } catch is WriteConflict {
                    if attempt == Self.recapAttempts { result.conflicted.append(url) }
                } catch {
                    result.failed.append(.init(
                        url: url, reason: "could not be written (\(error.localizedDescription))"))
                    break
                }
            }
        }
        if !result.written.isEmpty { recap = body }
        return result
    }

    /// A recap as it goes under `## Recap`: trimmed, and with no heading of
    /// the first or second level (they become `###`), so that the section
    /// ends where the next `## ` heading of the file begins.
    static func recapBody(_ markdown: String) -> String {
        markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n")
            .map { line -> String in
                let text = line.hasSuffix("\r") ? String(line.dropLast()) : line
                for marker in ["## ", "# "] where text.hasPrefix(marker) {
                    return "### " + text.dropFirst(marker.count)
                }
                return (text == "#" || text == "##") ? "" : text
            }
            .joined(separator: "\n")
    }

    /// `markdown` with `recap` in the app's own place: a `## Recap` section
    /// between the header list and `## Transcript`. Returns nil, and so
    /// nothing is to be written, when a `## Recap` section is there that is
    /// not the app's to replace.
    ///
    /// `own` is the recap the app wrote into this file before, if it did. A
    /// `## Recap` section before `## Transcript` is replaced only when it
    /// still begins with exactly those lines (and then only those lines are
    /// replaced; anything the user wrote under them stays). Any other
    /// `## Recap` section there is the user's: one they wrote by hand, or
    /// the app's after they edited it. A `## Recap` heading anywhere after
    /// `## Transcript` is the user's notes and neither touched nor in the
    /// way. In a file without `## Transcript` (the user rewrote it) the
    /// section goes after the title and the header list and no line is
    /// removed; a `## Recap` heading anywhere in such a file counts.
    /// Applying it again with the same recap as `own` changes nothing.
    static func insertingRecap(_ recap: String, into markdown: String,
                               replacing own: String? = nil) -> String? {
        var lines = markdown.components(separatedBy: "\n")
        func isHeading(_ line: String, _ heading: String) -> Bool {
            line.trimmingCharacters(in: .whitespaces) == heading
        }
        func isBlank(_ line: String) -> Bool {
            line.trimmingCharacters(in: .whitespaces).isEmpty
        }
        let section = [recapHeading, ""] + recap.components(separatedBy: "\n")
        let transcript = lines.firstIndex { isHeading($0, transcriptHeading) }
        // Where a recap section of the app's can be.
        let place = transcript ?? lines.endIndex
        var at: Int
        if let start = lines[..<place].firstIndex(where: { isHeading($0, recapHeading) }) {
            guard let own else { return nil }
            let ownLines = own.components(separatedBy: "\n")
            let first = lines[(start + 1)..<place].firstIndex { !isBlank($0) } ?? place
            let end = first + ownLines.count
            guard end <= place, Array(lines[first..<end]) == ownLines,
                  end == place || isBlank(lines[end])
                    || lines[end].hasPrefix("## ") || lines[end].hasPrefix("# ")
            else { return nil }
            lines.removeSubrange(start..<end)
            at = start
        } else if let transcript {
            at = transcript
        } else {
            at = 0
            if lines.first?.hasPrefix("# ") == true {
                at = 1
                while at < lines.count, lines[at].hasPrefix("- ") { at += 1 }
            }
        }
        // One blank line before the section and one after, whatever blank
        // lines were there; no other line changes.
        var rest = Array(lines[at...])
        while let first = rest.first, isBlank(first) { rest.removeFirst() }
        var out = Array(lines[..<at])
        while let last = out.last, isBlank(last) { out.removeLast() }
        if !out.isEmpty { out.append("") }
        out += section + [""] + rest
        return out.joined(separator: "\n")
    }

    /// Replace `url` with `md` through a temp file and a rename. The file
    /// must still be what it was at `expecting`; if it is not (also when
    /// it is gone), nothing is replaced and `WriteConflict` is thrown. The
    /// look is the last thing before the rename, after the new version is
    /// on disk. Returns the stamp of what is at `url` now, taken from the
    /// temp file before the rename (a rename keeps identity, size and
    /// modification date), so a save by an editor right after the rename
    /// cannot be mistaken for the app's own version.
    @discardableResult
    private func write(_ md: String, to url: URL, expecting: FileStamp) throws -> FileStamp {
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp")
        try md.data(using: .utf8)!.write(to: tmp, options: .atomic)
        do {
            // The new version keeps what the person set on the file: its
            // permissions (a transcript closed to others stays closed) and
            // its extended attributes (Finder tags) and access list. Best
            // effort; neither changes the temp file's modification date.
            var info = stat()
            if lstat(url.path, &info) == 0 {
                _ = chmod(tmp.path, info.st_mode & 0o7777)
                _ = copyfile(url.path, tmp.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL))
            }
            guard let written = Self.stamp(tmp) else { throw CocoaError(.fileNoSuchFile) }
            try willReplace?(url)
            if Self.stamp(url) != expecting { throw WriteConflict() }
            if rename(tmp.path, url.path) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            didWrite?(url)
            return written
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    /// What is at this path now (the link itself, not what it points to).
    /// Nil when it cannot be told, which every caller takes as "not the
    /// file the app wrote".
    private static func stamp(_ url: URL) -> FileStamp? {
        try? lookUp(url)
    }

    /// Like `stamp`, but tells "nothing there" (nil) from "cannot be
    /// looked at" (throws: no permission on the folder, an I/O error).
    private static func lookUp(_ url: URL) throws -> FileStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return FileStamp(info)
    }

    /// The file behind an open descriptor, wherever its path is now.
    private static func stamp(descriptor: Int32) -> FileStamp? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return FileStamp(info)
    }

    func cancel() {
        try? handle.synchronize()
        try? handle.close()
    }

    static func hms(_ t: Double) -> String {
        let s = max(0, Int(t))
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    static func durationText(_ d: TimeInterval) -> String {
        let m = max(1, Int(d) / 60)
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }

    /// One timeline entry as a standalone line.
    static func renderEntry(_ segment: Segment) -> String {
        switch segment.kind {
        case .speech:
            return "[\(hms(segment.start))] \(segment.label): \(segment.text)"
        case .failed:
            let seconds = max(1, Int((segment.end - segment.start).rounded()))
            return "[\(hms(segment.start))] … transcription failed (\(segment.label), \(seconds) s) …"
        case .screenshot:
            // ora's entry. The path is in angle brackets, so it needs no
            // percent-encoding.
            return "[\(hms(segment.start))] Screenshot: ![Screenshot](<\(segment.text)>)"
        }
    }

    private func rewriteOpenParagraph() throws {
        guard let open = openParagraph else { return }
        let para = "[\(Self.hms(open.start))] \(open.label): \(open.texts.joined(separator: " "))\n\n"
        try handle.seek(toOffset: openParagraphOffset)
        try handle.write(contentsOf: para.data(using: .utf8)!)
        try handle.truncate(atOffset: openParagraphOffset + UInt64(para.utf8.count))
        try handle.synchronize()
        liveFileWritten()
    }

    private static func renderParagraphs(_ sorted: [Segment], mergeGap: Double) -> String {
        var out: [String] = []
        var open: (start: Double, end: Double, label: String, texts: [String])?
        func close() {
            if let o = open {
                out.append("[\(hms(o.start))] \(o.label): \(o.texts.joined(separator: " "))")
            }
            open = nil
        }
        for seg in sorted {
            guard seg.kind == .speech else {
                close()
                out.append(renderEntry(seg))
                continue
            }
            if var o = open, o.label == seg.label, seg.start - o.end <= mergeGap {
                o.texts.append(seg.text)
                o.end = seg.end
                open = o
            } else {
                close()
                open = (seg.start, seg.end, seg.label, [seg.text])
            }
        }
        close()
        return out.joined(separator: "\n\n") + (out.isEmpty ? "" : "\n")
    }
}
