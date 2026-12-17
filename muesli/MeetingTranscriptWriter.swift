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
//  it is on disk, so an edit by the user stays; only the app's own recap
//  section, in that place, is ever replaced.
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

    /// `<meeting folder>/transcript.md`.
    let fileURL: URL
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
    /// Modification date of the transcript as `finalize` left it, so a later
    /// rewrite (the Nemotron refinement) can tell whether the user has edited
    /// the file in the meantime.
    private var finalizedModified: Date?
    /// The recap above the transcript, once one was made (`setRecap`); a
    /// later rewrite keeps it.
    private(set) var recap: String?
    /// `rewriteFinal` wrote `transcript (refined).md` (the user had edited
    /// the transcript): a recap goes into that file too.
    private var refinedCopyURL: URL?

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
    init(folder: URL, date: Date, contextTitle: String? = nil, project: String? = nil) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH.mm"
        let base = "\(df.string(from: date)) \(Self.sanitizedTitle(contextTitle ?? "Meeting", fallback: "Meeting"))"
        let directory = Self.availableFolder(parent: folder, base: base)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let url = directory.appendingPathComponent("transcript.md")
        fileURL = url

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
        try stub.data(using: .utf8)!.write(to: url, options: .atomic)
        handle = try FileHandle(forWritingTo: url)
        openParagraphOffset = try handle.seekToEnd()
    }

    func append(start: Double, end: Double, label: String, text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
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
        segments.append(segment)
        // Close whatever paragraph is open: a marker never merges.
        openParagraphOffset = try handle.seekToEnd()
        openParagraph = nil
        try handle.write(contentsOf: (Self.renderEntry(segment) + "\n\n").data(using: .utf8)!)
        try handle.synchronize()
        openParagraphOffset = try handle.seekToEnd()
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
        segments.append(segment)
        openParagraphOffset = try handle.seekToEnd()
        openParagraph = nil
        try handle.write(contentsOf: (Self.renderEntry(segment) + "\n\n").data(using: .utf8)!)
        try handle.synchronize()
        openParagraphOffset = try handle.seekToEnd()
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

    /// Close the incremental file and atomically replace it with the final
    /// transcript. Can be called again (the refinement rewrites the file).
    func finalize(duration: TimeInterval, modelLine: String) throws {
        try? handle.close()
        try write(rendered(duration: duration, modelLine: modelLine), to: fileURL)
        finalizedModified = Self.modified(fileURL)
    }

    /// Write the transcript again after `finalize`, with the segments as they
    /// are now (the Nemotron refinement replaced them). If the file was
    /// edited since `finalize` wrote it, the edit is left alone and the new
    /// version goes to `transcript (refined).md` next to it. Returns the file
    /// written.
    @discardableResult
    func rewriteFinal(duration: TimeInterval, modelLine: String) throws -> URL {
        let md = rendered(duration: duration, modelLine: modelLine)
        let untouched = finalizedModified != nil && Self.modified(fileURL) == finalizedModified
        guard untouched else {
            let side = folderURL.appendingPathComponent("transcript (refined).md")
            try write(md, to: side)
            refinedCopyURL = side
            return side
        }
        try write(md, to: fileURL)
        finalizedModified = Self.modified(fileURL)
        return fileURL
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
        return recap.map { Self.insertingRecap($0, into: md) } ?? md
    }

    // MARK: - Recap

    /// What was said, for the recap: the speech paragraphs as in the file,
    /// without screenshots and failure markers.
    func recapSource() -> String {
        Self.renderParagraphs(segments.filter { $0.kind == .speech }.sorted { $0.start < $1.start },
                              mergeGap: mergeGap)
    }

    /// Put `markdown` at the top of the finished transcript, as a `## Recap`
    /// section before `## Transcript` (replacing the recap that is there, and
    /// nothing else: see `insertingRecap`). The
    /// section goes into the file as it is on disk now, so what the user
    /// changed in it stays; each file is replaced atomically. It also goes
    /// into `transcript (refined).md` when the refinement wrote one. Returns
    /// the files written; a blank recap writes nothing.
    @discardableResult
    func setRecap(_ markdown: String) throws -> [URL] {
        let body = Self.recapBody(markdown)
        guard !body.isEmpty else { return [] }
        recap = body
        var written: [URL] = []
        for url in [fileURL] + (refinedCopyURL.map { [$0] } ?? []) {
            // A transcript the user moved or deleted is not made again.
            guard let data = try? Data(contentsOf: url),
                  let current = String(data: data, encoding: .utf8) else { continue }
            let untouched = url == fileURL && finalizedModified != nil
                && Self.modified(fileURL) == finalizedModified
            let updated = Self.insertingRecap(body, into: current)
            if updated != current { try write(updated, to: url) }
            if untouched { finalizedModified = Self.modified(fileURL) }
            written.append(url)
        }
        return written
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
    /// between the header list and `## Transcript`. Only a recap section in
    /// that place is ever replaced (up to the next heading of the first or
    /// second level); a `## Recap` heading anywhere after `## Transcript`
    /// is the user's and is not touched. In a file without `## Transcript`
    /// (the user rewrote it) the section goes after the title and the
    /// header list and no line is removed. Applying it again with the same
    /// recap changes nothing.
    static func insertingRecap(_ recap: String, into markdown: String) -> String {
        var lines = markdown.components(separatedBy: "\n")
        func isHeading(_ line: String, _ heading: String) -> Bool {
            line.trimmingCharacters(in: .whitespaces) == heading
        }
        func isBlank(_ line: String) -> Bool {
            line.trimmingCharacters(in: .whitespaces).isEmpty
        }
        let section = [recapHeading, ""] + recap.components(separatedBy: "\n")
        var at: Int
        if let transcript = lines.firstIndex(where: { isHeading($0, transcriptHeading) }) {
            at = transcript
            if let start = lines[..<transcript].firstIndex(where: { isHeading($0, recapHeading) }) {
                let end = lines[(start + 1)..<transcript]
                    .firstIndex { $0.hasPrefix("## ") || $0.hasPrefix("# ") } ?? transcript
                lines.removeSubrange(start..<end)
                at = start
            }
        } else {
            at = 0
            if lines.first?.hasPrefix("# ") == true {
                at = 1
                while at < lines.count, lines[at].hasPrefix("- ") { at += 1 }
            }
            // This very recap is there already: leave the file alone.
            let next = lines[at...].firstIndex { !isBlank($0) } ?? lines.endIndex
            if Array(lines[next...].prefix(section.count)) == section,
               next + section.count >= lines.count || isBlank(lines[next + section.count]) {
                return markdown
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

    private func write(_ md: String, to url: URL) throws {
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp")
        try md.data(using: .utf8)!.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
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
