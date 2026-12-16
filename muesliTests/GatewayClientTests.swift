//
//  GatewayClientTests.swift
//  muesliTests
//
//  The client against a fake gateway: docs/gateway-api.md, v1.
//

import Foundation
import Testing
@testable import muesli

struct GatewayClientTests {
    @Test func successMapsSentencesAndSendsTheContractRequest() async throws {
        let gw = FakeGateway([.json(200, FakeGateway.okBody)])
        let result = try await gw.client.transcribe(wav: FakeGateway.wav, language: "it",
                                                    config: gw.config)
        // Trimmed, blank sentence dropped, times untouched (chunk-relative).
        #expect(result.sentences == [
            AlignedSentence(text: "First sentence.", start: 0.48, end: 2.91),
            AlignedSentence(text: "Second one.", start: 3.2, end: 5.75),
        ])
        #expect(result.model == "parakeet-tdt-0.6b-v3")

        let request = try #require(gw.requests.first)
        #expect(gw.requests.count == 1)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path() == "/v1/transcribe")
        #expect(request.url?.query() == "language=it")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "audio/wav")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        #expect(gw.sleeps.delays.isEmpty)
    }

    @Test func noLanguageMeansNoQuery() async throws {
        let gw = FakeGateway([.json(200, FakeGateway.okBody)])
        _ = try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        #expect(gw.requests.first?.url?.query() == nil)
    }

    @Test func baseURLWithPathAndTrailingSlashIsKept() async throws {
        let gw = FakeGateway([.json(200, FakeGateway.okBody)])
        let config = try #require(GatewayConfig(urlString: "https://\(gw.host)/muesli/", apiKey: "k"))
        _ = try await gw.client.transcribe(wav: FakeGateway.wav, config: config)
        #expect(gw.requests.first?.url?.path() == "/muesli/v1/transcribe")
    }

    @Test func silenceIsAnEmptyTranscript() async throws {
        let gw = FakeGateway([.json(200, #"{"text":"","sentences":[],"duration":4.0,"model":"m"}"#)])
        let result = try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        #expect(result.sentences.isEmpty)
    }

    @Test func textWithoutSentencesBecomesOneSentenceSpanningTheChunk() async throws {
        let gw = FakeGateway([.json(200, #"{"text":" Hello there. ","sentences":[],"duration":4.5,"model":"m"}"#)])
        let result = try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        #expect(result.sentences == [AlignedSentence(text: "Hello there.", start: 0, end: 4.5)])
    }

    @Test func unauthorizedThrowsAtOnceWithoutRetry() async throws {
        let gw = FakeGateway([.json(401, #"{"error":"unauthorized"}"#)])
        await #expect(throws: GatewayError.unauthorized) {
            try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        }
        #expect(gw.requests.count == 1)
        #expect(gw.sleeps.delays.isEmpty)
    }

    @Test func tooLongIsPermanentAndCarriesTheReason() async throws {
        let gw = FakeGateway([.json(413, #"{"error":"too_long"}"#)])
        await #expect(throws: GatewayError.tooLarge(reason: "too_long")) {
            try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        }
        #expect(gw.requests.count == 1)
        #expect(gw.sleeps.delays.isEmpty)
    }

    @Test func unsupportedAudioIsPermanent() async throws {
        let gw = FakeGateway([.json(415, #"{"error":"unsupported_audio"}"#)])
        await #expect(throws: GatewayError.unsupportedAudio) {
            try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        }
        #expect(gw.requests.count == 1)
    }

    @Test func rateLimitWaitsRetryAfterThenSucceeds() async throws {
        let gw = FakeGateway([
            .json(429, #"{"error":"rate_limited"}"#, headers: ["Retry-After": "7"]),
            .json(200, FakeGateway.okBody),
        ])
        let result = try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        #expect(result.sentences.count == 2)
        #expect(gw.requests.count == 2)
        #expect(gw.sleeps.delays == [7])
    }

    @Test func retryAfterIsCapped() async throws {
        let gw = FakeGateway([
            .json(503, #"{"error":"upstream_unavailable"}"#, headers: ["Retry-After": "3600"]),
            .json(200, FakeGateway.okBody),
        ])
        _ = try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        #expect(gw.sleeps.delays == [60])
    }

    @Test func upstreamUnavailableThenSuccessBacksOffOnce() async throws {
        let gw = FakeGateway([
            .json(503, #"{"error":"upstream_unavailable"}"#),
            .json(200, FakeGateway.okBody),
        ])
        let result = try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        #expect(result.sentences.count == 2)
        #expect(gw.requests.count == 2)
        #expect(gw.sleeps.delays == [1])
    }

    @Test func upstreamErrorIsRetriedToo() async throws {
        let gw = FakeGateway([.json(502, #"{"error":"upstream_error"}"#), .json(200, FakeGateway.okBody)])
        _ = try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        #expect(gw.requests.count == 2)
    }

    @Test func stillFailingGivesUpAfterTheLastAttemptWithExponentialBackoff() async throws {
        let gw = FakeGateway([.json(503, #"{"error":"upstream_unavailable"}"#)])
        await #expect(throws: GatewayError.upstream(status: 503, retryAfter: nil)) {
            try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        }
        #expect(gw.requests.count == 5)
        #expect(gw.sleeps.delays == [1, 2, 4, 8])
    }

    @Test func singlePolicyTriesOnce() async throws {
        let gw = FakeGateway([.json(503, "{}")])
        await #expect(throws: GatewayError.self) {
            try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config, policy: .single)
        }
        #expect(gw.requests.count == 1)
        #expect(gw.sleeps.delays.isEmpty)
    }

    @Test func offlineIsRetriedThenReportedAsTransport() async throws {
        let gw = FakeGateway([.offline(), .json(200, FakeGateway.okBody)])
        _ = try await gw.client.transcribe(wav: FakeGateway.wav, config: gw.config)
        #expect(gw.requests.count == 2)

        let down = FakeGateway([.offline()])
        do {
            _ = try await down.client.transcribe(wav: FakeGateway.wav, config: down.config)
            Issue.record("expected a transport error")
        } catch let error as GatewayError {
            guard case .transport = error else {
                Issue.record("expected .transport, got \(error)")
                return
            }
        }
        #expect(down.requests.count == 5)
    }

    @Test func otherStatusAndGarbageBodyArePermanent() async throws {
        let server = FakeGateway([.json(500, "oops")])
        await #expect(throws: GatewayError.http(status: 500)) {
            try await server.client.transcribe(wav: FakeGateway.wav, config: server.config)
        }
        #expect(server.requests.count == 1)

        let garbage = FakeGateway([.json(200, "<html>tunnel error</html>")])
        await #expect(throws: GatewayError.badResponse) {
            try await garbage.client.transcribe(wav: FakeGateway.wav, config: garbage.config)
        }
        #expect(garbage.requests.count == 1)
    }

    @Test func healthReportsUpstreamAndUsesTheKey() async throws {
        let gw = FakeGateway([.json(200, #"{"ok":true,"upstream":"down"}"#)])
        let health = try await gw.client.health(config: gw.config)
        #expect(health == GatewayHealth(ok: true, upstream: "down"))
        let request = try #require(gw.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path() == "/v1/health")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
    }

    @Test func healthWithABadKeyIsUnauthorizedAndNeverRetried() async throws {
        let gw = FakeGateway([.json(401, #"{"error":"unauthorized"}"#)])
        await #expect(throws: GatewayError.unauthorized) {
            try await gw.client.health(config: gw.config)
        }
        let down = FakeGateway([.json(503, "{}")])
        await #expect(throws: GatewayError.self) { try await down.client.health(config: down.config) }
        #expect(down.requests.count == 1)
    }
}

struct GatewayConfigTests {
    @Test func httpsIsAcceptedAndPlainHttpOnlyForLoopback() {
        #expect(GatewayConfig(urlString: " https://muesli.example.org ", apiKey: "k") != nil)
        #expect(GatewayConfig(urlString: "http://127.0.0.1:8791", apiKey: "k") != nil)
        #expect(GatewayConfig(urlString: "http://localhost:8791", apiKey: "k") != nil)
        #expect(GatewayConfig(urlString: "http://muesli.example.org", apiKey: "k") == nil)
        #expect(GatewayConfig(urlString: "http://192.0.2.10:8791", apiKey: "k") == nil)
        #expect(GatewayConfig(urlString: "ftp://muesli.example.org", apiKey: "k") == nil)
        #expect(GatewayConfig(urlString: "muesli.example.org", apiKey: "k") == nil)
        #expect(GatewayConfig(urlString: "", apiKey: "k") == nil)
    }

    @Test func aKeyIsRequiredAndTrimmed() {
        #expect(GatewayConfig(urlString: "https://a.example", apiKey: "  ") == nil)
        #expect(GatewayConfig(urlString: "https://a.example", apiKey: " k\n")?.apiKey == "k")
    }
}

struct WAVEncoderTests {
    @Test func writesA16kMono16BitHeaderAndClampedSamples() {
        let data = WAVEncoder.mono16([0, 1, -1, 2, 0.5])
        #expect(data.count == 44 + 10)
        #expect(String(decoding: data[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: data[8..<16], as: UTF8.self) == "WAVEfmt ")
        func u16(_ at: Int) -> UInt16 { UInt16(data[at]) | UInt16(data[at + 1]) << 8 }
        func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
        #expect(u32(4) == 36 + 10)
        #expect(u16(20) == 1)            // PCM
        #expect(u16(22) == 1)            // mono
        #expect(u32(24) == 16_000)
        #expect(u32(28) == 32_000)       // byte rate
        #expect(u16(32) == 2)            // block align
        #expect(u16(34) == 16)           // bits
        #expect(u32(40) == 10)
        func sample(_ i: Int) -> Int16 { Int16(bitPattern: u16(44 + i * 2)) }
        #expect(sample(0) == 0)
        #expect(sample(1) == 32_767)
        #expect(sample(2) == -32_767)
        #expect(sample(3) == 32_767)     // clamped
        #expect(sample(4) == 16_383)
    }
}

struct GatewayCircuitTests {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func healthySends() {
        #expect(GatewayCircuit().decision(now: t0) == .send)
    }

    @Test func outageSkipsDuringCoolDownThenProbesThenRecovers() {
        var circuit = GatewayCircuit()
        circuit.recordFailure(.upstream(status: 503, retryAfter: nil), now: t0)
        #expect(circuit.isOpen)
        #expect(circuit.decision(now: t0.addingTimeInterval(29)) == .skip)
        #expect(circuit.decision(now: t0.addingTimeInterval(30)) == .probe)
        // A failed probe pushes the cool-down out again.
        circuit.recordFailure(.transport("offline"), now: t0.addingTimeInterval(30))
        #expect(circuit.decision(now: t0.addingTimeInterval(45)) == .skip)
        circuit.recordSuccess()
        #expect(!circuit.isOpen)
        #expect(circuit.decision(now: t0.addingTimeInterval(46)) == .send)
    }

    @Test func unauthorizedHaltsUntilReset() {
        var circuit = GatewayCircuit()
        circuit.recordFailure(.unauthorized, now: t0)
        #expect(circuit.unauthorized)
        #expect(circuit.decision(now: t0.addingTimeInterval(3_600)) == .skip)
        circuit.reset()
        #expect(circuit.decision(now: t0) == .send)
    }

    @Test func aBadChunkDoesNotOpenTheCircuit() {
        var circuit = GatewayCircuit()
        circuit.recordFailure(.tooLarge(reason: "too_long"), now: t0)
        circuit.recordFailure(.unsupportedAudio, now: t0)
        circuit.recordFailure(.badResponse, now: t0)
        #expect(!circuit.isOpen)
    }
}

struct GatewaySettingsTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "muesli-gateway-settings-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    @Test func keyGoesToTheSecretStoreAndNeverToUserDefaults() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = InMemorySecretStore()
        let settings = GatewaySettings(defaults: defaults, secrets: secrets)
        settings.urlString = "https://gateway.example"
        settings.setAPIKey("  sk-very-secret  ")

        #expect(secrets.read() == "sk-very-secret")
        #expect(settings.config?.apiKey == "sk-very-secret")
        let stored = defaults.persistentDomain(forName: suite) ?? [:]
        #expect(stored["gatewayURL"] as? String == "https://gateway.example")
        #expect(!stored.values.contains { "\($0)".contains("sk-very-secret") })

        // A fresh launch reads both back.
        let relaunched = GatewaySettings(defaults: defaults, secrets: secrets)
        #expect(relaunched.isConfigured)
        #expect(relaunched.apiKey == "sk-very-secret")
    }

    @Test func clearingTheKeyRemovesItAndUnconfigures() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = InMemorySecretStore("old")
        let settings = GatewaySettings(defaults: defaults, secrets: secrets)
        settings.urlString = "https://gateway.example"
        settings.setAPIKey("")
        #expect(secrets.read() == nil)
        #expect(!settings.isConfigured)
        #expect(settings.configurationProblem == "Enter your personal API key.")
    }

    @Test func testConnectionReportsOkAndFailure() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let gw = FakeGateway([.json(200, #"{"ok":true,"upstream":"up"}"#),
                              .json(401, #"{"error":"unauthorized"}"#)])
        let settings = GatewaySettings(defaults: defaults, secrets: InMemorySecretStore("k"))
        settings.urlString = "https://\(gw.host)"
        var changes = 0
        settings.onChange = { changes += 1 }

        await settings.testConnection(using: gw.client)
        #expect(settings.status == .ok(upstream: "up"))
        #expect(changes == 1)            // a passing test lets a halted meeting resume

        await settings.testConnection(using: gw.client)
        #expect(settings.status == .failed("API key rejected — check it in Settings"))
        #expect(changes == 1)
    }

    @Test func changingUrlOrKeyNotifiesAndForgetsTheOldStatus() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = GatewaySettings(defaults: defaults, secrets: InMemorySecretStore("k"))
        var changes = 0
        settings.onChange = { changes += 1 }
        settings.markUnauthorized()
        settings.urlString = "https://other.example"
        #expect(settings.status == .unknown)
        settings.setAPIKey("k2")
        settings.setAPIKey("k2")         // no change, no notification
        #expect(changes == 2)
    }
}
