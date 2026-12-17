//
//  ProjectListTests.swift
//  muesliTests
//
//  The shared project list: the name rules, the cache with its waiting
//  names against a fake gateway (docs/gateway-api.md, v1.2), and the
//  transcript's project line.
//

import Foundation
import Testing
@testable import muesli

struct ProjectNamesTests {
    @Test func cleanTrimsCollapsesAndComposes() {
        #expect(ProjectNames.clean("  alpha   beta \u{00a0} gamma ") == "alpha beta gamma")
        #expect(ProjectNames.clean("alpha\nbeta\tgamma\u{2028}delta\u{0}") == "alpha beta gamma delta")
        #expect(ProjectNames.clean("cafe\u{0301}") == "caf\u{00e9}")
        #expect(ProjectNames.clean(" \n ") == "")
    }

    @Test func cleanDropsInvisibleFormatCharacters() {
        #expect(ProjectNames.clean("al\u{200B}pha") == "alpha")
        #expect(ProjectNames.clean("\u{202E}alpha\u{2069} \u{FEFF}beta\u{200D}") == "alpha beta")
        #expect(ProjectNames.clean("\u{200B}\u{200C}") == "")
        // So a name that differs only by them is the same project.
        #expect(ProjectNames.match("al\u{200B}pha", in: ["Alpha"]) == "Alpha")
        #expect(ProjectNames.merged(["alpha", "al\u{200D}pha"]) == ["alpha"])
    }

    @Test func listableNamesFollowTheGatewayRules() {
        #expect(ProjectNames.isListable("alpha"))
        #expect(ProjectNames.isListable(String(repeating: "x", count: 60)))
        #expect(!ProjectNames.isListable(String(repeating: "x", count: 61)))
        #expect(!ProjectNames.isListable(""))
        #expect(!ProjectNames.isListable("#alpha"))
        #expect(!ProjectNames.isListable("al\u{200B}pha"))
        #expect(!ProjectNames.isListable("\u{202E}alpha"))
        #expect(!ProjectNames.isListable("al\u{7}pha"))
    }

    @Test func mergeKeepsOrderAndTheFirstSpelling() {
        #expect(ProjectNames.merged(["Alpha", "beta", "ALPHA"], ["Beta", " gamma ", ""])
                == ["Alpha", "beta", "gamma"])
    }

    @Test func matchIgnoresCaseAndSpacing() {
        let list = ["Alpha", "Beta Two"]
        #expect(ProjectNames.match("  beta   two ", in: list) == "Beta Two")
        #expect(ProjectNames.match("ALPHA", in: list) == "Alpha")
        #expect(ProjectNames.match("alph", in: list) == nil)
    }

    @Test func completionIsTheRestOfTheFirstPrefixMatch() {
        let list = ["Alpha", "albatross", "Beta"]
        #expect(ProjectNames.completion(for: "a", in: list) == "lpha")
        #expect(ProjectNames.completion(for: "AL", in: list) == "pha")
        #expect(ProjectNames.completion(for: "alb", in: list) == "atross")
        #expect(ProjectNames.completion(for: "b", in: list) == "eta")
        #expect(ProjectNames.completion(for: "x", in: list) == nil)
        #expect(ProjectNames.completion(for: "", in: list) == nil)
        #expect(ProjectNames.completion(for: "lph", in: list) == nil)
    }

    @Test func aTypedProjectIsNotPushedOnToALongerOne() {
        let list = ["alpha two", "Alpha"]
        #expect(ProjectNames.completion(for: "alph", in: list) == "a two")
        #expect(ProjectNames.completion(for: "alpha", in: list) == nil)
        #expect(ProjectNames.completion(for: "alpha ", in: list) == "two")
    }

    @Test func completionsListEveryMatchForTheArrowKeys() {
        let list = ["Alpha", "Beta", "alpine"]
        #expect(ProjectNames.completions(for: "", in: list) == list)
        #expect(ProjectNames.completions(for: "al", in: list) == ["pha", "pine"])
        #expect(ProjectNames.completions(for: "beta", in: list) == [""])
        #expect(ProjectNames.completions(for: "z", in: list).isEmpty)
    }
}

@MainActor
struct ProjectStoreTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "muesli-project-tests-\(UUID().uuidString)")!
    }

    private func paths(_ gw: FakeGateway) -> [String] {
        gw.requests.map { "\($0.httpMethod ?? "") \($0.url?.path() ?? "")" }
    }

    @Test func startsEmptyAndWithoutRequests() {
        let store = ProjectStore(defaults: makeDefaults())
        #expect(store.suggestions.isEmpty)
        #expect(store.use(nil, client: GatewayClient(), config: nil) == nil)
        #expect(store.use("   ", client: GatewayClient(), config: nil) == nil)
    }

    @Test func refreshReplacesTheCacheWithTheGatewaysList() async {
        let defaults = makeDefaults()
        defaults.set(["alpha", "old one"], forKey: "projectList")
        let gw = FakeGateway([.json(200, #"{"projects":["alpha","Beta","ALPHA"]}"#)])
        let store = ProjectStore(defaults: defaults)
        // The cache is there before any answer.
        #expect(store.suggestions == ["alpha", "old one"])
        store.refresh(client: gw.client, config: gw.config)
        await store.settle()
        // A name the operator removed is gone; repeats are folded.
        #expect(store.suggestions == ["alpha", "Beta"])
        #expect(paths(gw) == ["GET /v1/projects"])
        #expect(gw.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        // And it is what the next launch starts with.
        #expect(ProjectStore(defaults: defaults).suggestions == ["alpha", "Beta"])
    }

    @Test func offlineKeepsTheCache() async {
        let defaults = makeDefaults()
        defaults.set(["alpha"], forKey: "projectList")
        let gw = FakeGateway([.offline()])
        let store = ProjectStore(defaults: defaults)
        store.refresh(client: gw.client, config: gw.config)
        await store.settle()
        #expect(store.suggestions == ["alpha"])
    }

    @Test func aGatewayWithoutAListKeepsTheCache() async {
        let defaults = makeDefaults()
        defaults.set(["alpha"], forKey: "projectList")
        let gw = FakeGateway([.json(404, #"{"error":"not_found"}"#)])
        let store = ProjectStore(defaults: defaults)
        store.refresh(client: gw.client, config: gw.config)
        await store.settle()
        #expect(store.suggestions == ["alpha"])
    }

    @Test func aKnownProjectComesBackInTheListsSpellingWithoutARequest() async {
        let defaults = makeDefaults()
        defaults.set(["Alpha", "Beta Two"], forKey: "projectList")
        let gw = FakeGateway([.json(200, #"{"projects":[]}"#)])
        let store = ProjectStore(defaults: defaults)
        #expect(store.use(" beta  TWO ", client: gw.client, config: gw.config) == "Beta Two")
        await store.settle()
        #expect(gw.requests.isEmpty)
        #expect(store.pending.isEmpty)
    }

    @Test func aNewProjectIsListedAtOnceAndSentInTheBackground() async {
        let defaults = makeDefaults()
        defaults.set(["alpha"], forKey: "projectList")
        let gw = FakeGateway([.json(201, #"{"projects":["alpha","beta","gamma"]}"#)])
        let store = ProjectStore(defaults: defaults)
        #expect(store.use("  gamma ", client: gw.client, config: gw.config) == "gamma")
        // Before the gateway has answered.
        #expect(store.suggestions == ["alpha", "gamma"])
        #expect(store.pending == ["gamma"])
        await store.settle()
        #expect(paths(gw) == ["POST /v1/projects"])
        #expect(gw.requests.first?.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(store.pending.isEmpty)
        // The answer carries the list, with what others added meanwhile.
        #expect(store.suggestions == ["alpha", "beta", "gamma"])
    }

    @Test func aFailedAddWaitsAndIsSentWhenThePromptNextOpens() async {
        let defaults = makeDefaults()
        defaults.set(["alpha"], forKey: "projectList")
        let gw = FakeGateway([.offline()])
        var store = ProjectStore(defaults: defaults)
        #expect(store.use("gamma", client: gw.client, config: gw.config) == "gamma")
        await store.settle()
        #expect(store.pending == ["gamma"])
        #expect(store.suggestions == ["alpha", "gamma"])

        // Still waiting after a relaunch; using it again does not queue it twice.
        store = ProjectStore(defaults: defaults)
        #expect(store.suggestions == ["alpha", "gamma"])
        #expect(store.use("GAMMA", client: gw.client, config: gw.config) == "gamma")
        #expect(store.pending == ["gamma"])

        // A fetch that fails as well changes nothing.
        store.refresh(client: gw.client, config: gw.config)
        await store.settle()
        #expect(store.suggestions == ["alpha", "gamma"])

        let before = gw.requests.count
        gw.script([.json(201, #"{"projects":["alpha","gamma"]}"#),
                   .json(200, #"{"projects":["alpha","gamma","delta"]}"#)])
        store.refresh(client: gw.client, config: gw.config)
        await store.settle()
        #expect(Array(paths(gw)[before...]) == ["POST /v1/projects", "GET /v1/projects"])
        #expect(store.pending.isEmpty)
        #expect(store.suggestions == ["alpha", "gamma", "delta"])
        #expect(ProjectStore(defaults: defaults).pending.isEmpty)
    }

    @Test func aWaitingNameSurvivesAFetchThatDoesNotHaveIt() async {
        let defaults = makeDefaults()
        defaults.set(["gamma"], forKey: "projectPending")
        // The add is refused for now (a rejected key), the fetch answers.
        let gw = FakeGateway([.json(503, #"{"error":"projects_unavailable"}"#),
                              .json(200, #"{"projects":["alpha"]}"#)])
        let store = ProjectStore(defaults: defaults)
        store.refresh(client: gw.client, config: gw.config)
        await store.settle()
        #expect(store.suggestions == ["alpha", "gamma"])
        #expect(store.pending == ["gamma"])
    }

    @Test func aNameTheGatewayRefusesIsNotAskedAgain() async {
        for status in [400, 409] {
            let defaults = makeDefaults()
            let gw = FakeGateway([.json(status, #"{"error":"invalid_name"}"#),
                                  .json(200, #"{"projects":["alpha"]}"#)])
            let store = ProjectStore(defaults: defaults)
            #expect(store.use("gamma", client: gw.client, config: gw.config) == "gamma")
            store.refresh(client: gw.client, config: gw.config)
            await store.settle()
            #expect(store.pending.isEmpty)
            #expect(store.suggestions == ["alpha"])
            #expect(paths(gw) == ["POST /v1/projects", "GET /v1/projects"])
        }
    }

    @Test func formatCharactersNeverReachTheListOrTheGateway() async {
        let defaults = makeDefaults()
        defaults.set(["alpha"], forKey: "projectList")
        let gw = FakeGateway([.json(201, #"{"projects":["alpha","gamma"]}"#)])
        let store = ProjectStore(defaults: defaults)
        // The same project as one in the list: no request.
        #expect(store.use("al\u{200B}pha", client: gw.client, config: gw.config) == "alpha")
        await store.settle()
        #expect(gw.requests.isEmpty)
        // A new one goes out without them.
        #expect(store.use("\u{202E}gam\u{200D}ma", client: gw.client, config: gw.config) == "gamma")
        #expect(store.pending == ["gamma"])
        await store.settle()
        #expect(store.suggestions == ["alpha", "gamma"])
    }

    @Test func aNameThatCannotBeListedStillNamesTheMeeting() async {
        let gw = FakeGateway([.json(200, #"{"projects":[]}"#)])
        let store = ProjectStore(defaults: makeDefaults())
        let long = String(repeating: "x", count: 61)
        #expect(store.use(long, client: gw.client, config: gw.config) == long)
        #expect(store.use("#alpha", client: gw.client, config: gw.config) == "#alpha")
        await store.settle()
        #expect(store.suggestions.isEmpty)
        #expect(gw.requests.isEmpty)
    }

    @Test func withoutAGatewayANewNameIsKeptLocally() async {
        let defaults = makeDefaults()
        let store = ProjectStore(defaults: defaults)
        #expect(store.use("gamma", client: GatewayClient(), config: nil) == "gamma")
        store.refresh(client: GatewayClient(), config: nil)
        await store.settle()
        #expect(store.suggestions == ["gamma"])
        #expect(ProjectStore(defaults: defaults).pending == ["gamma"])
    }
}

struct ProjectClientTests {
    @Test func addAcceptsBoth200And201() async throws {
        for status in [200, 201] {
            let gw = FakeGateway([.json(status, #"{"projects":["alpha","beta"]}"#)])
            #expect(try await gw.client.addProject(name: "beta", config: gw.config) == ["alpha", "beta"])
        }
    }

    @Test func errorsMapLikeTheOtherRoutes() async throws {
        var gw = FakeGateway([.json(401, #"{"error":"unauthorized"}"#)])
        await #expect(throws: GatewayError.unauthorized) {
            try await gw.client.projects(config: gw.config)
        }
        gw = FakeGateway([.json(409, #"{"error":"too_many_projects"}"#)])
        await #expect(throws: GatewayError.http(status: 409)) {
            try await gw.client.addProject(name: "beta", config: gw.config)
        }
        gw = FakeGateway([.json(200, #"{"ok":true}"#)])
        await #expect(throws: GatewayError.badResponse) {
            try await gw.client.projects(config: gw.config)
        }
        #expect(gw.sleeps.delays.isEmpty)
    }
}

struct ProjectTranscriptTests {
    private func makeWriter(project: String?, title: String? = nil) throws -> MeetingTranscriptWriter {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-project-tests-\(UUID().uuidString)")
        var comps = DateComponents()
        (comps.year, comps.month, comps.day, comps.hour, comps.minute) = (2026, 8, 6, 14, 32)
        let date = Calendar.current.date(from: comps)!
        return try MeetingTranscriptWriter(folder: dir, date: date, contextTitle: title,
                                           project: project)
    }

    @Test func projectLineIsInTheStubAndTheFinalFile() throws {
        let w = try makeWriter(project: "alpha", title: "Weekly sync")
        #expect(w.project == "alpha")
        let stub = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(stub == "# Weekly sync\n- Started: 2026-08-06 14:32\n- Project: alpha\n\n## Transcript\n\n")
        // The folder is named as before.
        #expect(w.folderURL.lastPathComponent == "2026-08-06 14.32 Weekly sync")

        try w.append(start: 1, end: 2, label: "You", text: "Hi.")
        try w.finalize(duration: 65, modelLine: "m")
        let final = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(final.hasPrefix(
            "# Weekly sync\n- Started: 2026-08-06 14:32\n- Project: alpha\n- Duration: 1m\n- Model: m\n\n## Transcript\n\n"))

        // The refinement's rewrite keeps it.
        try w.rewriteFinal(duration: 65, modelLine: "refined")
        #expect(try String(contentsOf: w.fileURL, encoding: .utf8).contains("\n- Project: alpha\n"))
    }

    @Test func noProjectMeansNoLine() throws {
        for project in [nil, "", "  \n "] as [String?] {
            let w = try makeWriter(project: project)
            #expect(w.project == nil)
            let stub = try String(contentsOf: w.fileURL, encoding: .utf8)
            #expect(stub == "# Meeting 2026-08-06 14:32\n- Started: 2026-08-06 14:32\n\n## Transcript\n\n")
            try w.finalize(duration: 65, modelLine: "m")
            #expect(!(try String(contentsOf: w.fileURL, encoding: .utf8)).contains("Project"))
        }
    }

    @Test func aProjectIsAlwaysOneLine() throws {
        let w = try makeWriter(project: " alpha\n## Transcript ")
        #expect(w.project == "alpha ## Transcript")
        let stub = try String(contentsOf: w.fileURL, encoding: .utf8)
        #expect(stub.contains("\n- Project: alpha ## Transcript\n\n## Transcript\n\n"))
    }
}
