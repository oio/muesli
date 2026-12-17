//
//  ProjectList.swift
//  muesli
//
//  The shared project list (docs/gateway-api.md, v1.2). A meeting can be
//  given a project in the start prompt; the names come from one list on the
//  gateway that everyone with a key shares, and a name nobody used before is
//  added to it for everyone.
//
//  `ProjectNames` has the rules as pure functions (the same ones the gateway
//  applies). `ProjectStore` keeps the last list the gateway sent and the
//  names that still have to be sent, both in UserDefaults, so the prompt has
//  completions at once and offline. No request here ever holds a meeting up.
//  Project names can be the names of clients: they are never logged.
//

import Foundation
import os

nonisolated enum ProjectNames {
    /// The gateway's limit, in Unicode scalars.
    static let maxLength = 60
    /// The gateway's cap on the list.
    static let maxCount = 500

    /// A name as it is stored and written: Unicode NFC, control characters
    /// and line breaks taken as spaces, invisible format characters
    /// (zero-width ones, direction overrides, a BOM: the gateway refuses
    /// them) dropped, runs of whitespace as one space, no space at either
    /// end. Empty when nothing is left.
    static func clean(_ raw: String) -> String {
        var spaced = String.UnicodeScalarView()
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: spaced.append(" ")
            case .format: continue
            default: spaced.append(scalar)
            }
        }
        return String(spaced).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .precomposedStringWithCanonicalMapping
    }

    /// Whether a cleaned name may go into the shared list. A leading `#` is a
    /// comment in the gateway's file.
    static func isListable(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.count <= maxLength && !name.hasPrefix("#")
            && !name.unicodeScalars.contains {
                switch $0.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator: true
                default: false
                }
            }
    }

    /// What two spellings of one project have in common.
    static func key(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    /// The lists one after another, each project once: the first spelling wins.
    static func merged(_ lists: [String]...) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for name in lists.joined() {
            let name = clean(name)
            guard !name.isEmpty, seen.insert(key(name)).inserted else { continue }
            out.append(name)
        }
        return out
    }

    /// The list's own spelling of `name`, if the project is in it.
    static func match(_ name: String, in list: [String]) -> String? {
        let wanted = key(clean(name))
        return list.first { key($0) == wanted }
    }

    /// The rest of each project that starts with `typed`, without regard to
    /// case, in list order (an exact match has an empty rest).
    static func completions(for typed: String, in list: [String]) -> [String] {
        list.compactMap { name in
            let whole = name as NSString
            guard !typed.isEmpty else { return name }
            let range = whole.range(of: typed, options: [.caseInsensitive, .anchored])
            return range.location == NSNotFound ? nil : whole.substring(from: range.length)
        }
    }

    /// What to show, selected, after the text someone is typing: the rest of
    /// the first project that starts with it. Nil when nothing does, when
    /// nothing is typed, or when the text already is a project (so `alpha`
    /// is not pushed on to `alpha two`).
    static func completion(for typed: String, in list: [String]) -> String? {
        guard !typed.isEmpty else { return nil }
        let rests = completions(for: typed, in: list)
        guard !rests.contains(""), let first = rests.first else { return nil }
        return first
    }
}

@MainActor
final class ProjectStore {
    private static let listKey = "projectList"
    private static let pendingKey = "projectPending"

    private let log = Logger(subsystem: "studio.oio.muesli", category: "Projects")
    private let defaults: UserDefaults
    /// The list as the gateway last sent it.
    private(set) var cached: [String] {
        didSet { defaults.set(cached, forKey: Self.listKey) }
    }
    /// Names used here that the gateway has not taken yet.
    private(set) var pending: [String] {
        didSet { defaults.set(pending, forKey: Self.pendingKey) }
    }
    /// Requests run one after another, so a late answer cannot undo a newer one.
    private var work: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        cached = ProjectNames.merged(defaults.stringArray(forKey: Self.listKey) ?? [])
        pending = ProjectNames.merged(defaults.stringArray(forKey: Self.pendingKey) ?? [])
    }

    /// What the prompt completes from: the gateway's list, then the names
    /// still waiting to be sent.
    var suggestions: [String] { ProjectNames.merged(cached, pending) }

    /// The start prompt opened: send what is waiting, then fetch the list.
    /// Returns at once; `suggestions` changes when the answers arrive.
    func refresh(client: GatewayClient, config: GatewayConfig?) {
        enqueue(client: client, config: config, fetch: true)
    }

    /// A meeting starts with this project (as typed). Returns the name for
    /// the transcript, in the list's spelling when the project is known, or
    /// nil for none. A new name is in `suggestions` at once and is sent to
    /// the gateway in the background.
    func use(_ raw: String?, client: GatewayClient, config: GatewayConfig?) -> String? {
        let name = ProjectNames.clean(raw ?? "")
        guard !name.isEmpty else { return nil }
        if let known = ProjectNames.match(name, in: suggestions) { return known }
        guard ProjectNames.isListable(name) else { return name }
        pending.append(name)
        enqueue(client: client, config: config, fetch: false)
        return name
    }

    /// Waits for the requests started so far (the tests use it).
    func settle() async {
        await work?.value
    }

    private func enqueue(client: GatewayClient, config: GatewayConfig?, fetch: Bool) {
        guard let config else { return }
        let previous = work
        work = Task { [weak self] in
            await previous?.value
            await self?.sync(client: client, config: config, fetch: fetch)
        }
    }

    private func sync(client: GatewayClient, config: GatewayConfig, fetch: Bool) async {
        for name in pending {
            do {
                let list = try await client.addProject(name: name, config: config)
                cached = Self.accepted(list)
                drop(name)
            } catch GatewayError.http(let status) where status == 400 || status == 409 {
                // The gateway will never take this one: do not ask again.
                log.info("A project name was refused (\(status))")
                drop(name)
            } catch {
                // Offline, a rejected key, a gateway without a list: the
                // names stay and are tried again when the prompt next opens.
                break
            }
        }
        guard fetch, let list = try? await client.projects(config: config) else { return }
        cached = Self.accepted(list)
    }

    private func drop(_ name: String) {
        let key = ProjectNames.key(name)
        pending.removeAll { ProjectNames.key($0) == key }
    }

    private static func accepted(_ list: [String]) -> [String] {
        Array(ProjectNames.merged(list).prefix(ProjectNames.maxCount))
    }
}
