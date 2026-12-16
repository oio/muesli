//
//  GatewaySettings.swift
//  muesli
//
//  Where the gateway lives and the personal API key that opens it. The URL
//  is a plain preference; the key lives only in the Keychain (never in
//  UserDefaults, never in a log line) and is read into memory once.
//

import Foundation
import Observation
import Security

/// Storage for the one secret muesli has. A protocol so tests use memory
/// instead of the login keychain.
nonisolated protocol SecretStore: Sendable {
    func read() -> String?
    /// Empty or nil removes the item.
    func write(_ value: String?) throws
}

nonisolated struct KeychainSecretStore: SecretStore {
    var service = "studio.oio.muesli.gateway"
    var account = "api-key"

    struct KeychainError: Error, Equatable { var status: OSStatus }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func read() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ value: String?) throws {
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError(status: status)
            }
            return
        }
        let data = Data(value.utf8)
        var status = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "muesli gateway API key"
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}

nonisolated final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    init(_ value: String? = nil) { self.value = value }
    func read() -> String? { lock.withLock { value } }
    func write(_ value: String?) throws {
        lock.withLock { self.value = (value?.isEmpty == false) ? value : nil }
    }
}

@MainActor
@Observable
final class GatewaySettings {
    enum Status: Equatable {
        case unknown
        case testing
        case ok(upstream: String)
        case failed(String)
    }

    static let urlKey = "gatewayURL"
    /// oio's public gateway. A URL saved in Settings wins.
    static let defaultURL = "https://muesli.oio.party"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let secrets: SecretStore
    /// Called when the URL or key changes, or a test passes: the meeting
    /// session resumes sending after a 401 halt.
    @ObservationIgnored var onChange: (() -> Void)?

    var urlString: String {
        didSet {
            guard urlString != oldValue else { return }
            defaults.set(urlString, forKey: Self.urlKey)
            status = .unknown
            onChange?()
        }
    }
    /// Held in memory for the session; written through to the Keychain.
    private(set) var apiKey: String
    private(set) var status: Status = .unknown
    /// Set when the Keychain refused the write; the key then only lasts
    /// until quit.
    private(set) var keySaveError: String?

    init(defaults: UserDefaults = .standard, secrets: SecretStore = KeychainSecretStore()) {
        self.defaults = defaults
        self.secrets = secrets
        urlString = defaults.string(forKey: Self.urlKey) ?? Self.defaultURL
        apiKey = secrets.read() ?? ""
    }

    var hasKey: Bool { !apiKey.isEmpty }
    var config: GatewayConfig? { GatewayConfig(urlString: urlString, apiKey: apiKey) }
    var isConfigured: Bool { config != nil }

    /// Why `config` is nil, for the Settings footnote. Nil when it is fine.
    var configurationProblem: String? {
        let url = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.isEmpty { return "Enter the gateway URL." }
        if GatewayConfig.validatedURL(url) == nil {
            return "The gateway URL must start with https:// (http:// only for localhost)."
        }
        if !hasKey { return "Enter your personal API key." }
        return nil
    }

    func setAPIKey(_ newValue: String) {
        let key = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key != apiKey else { return }
        apiKey = key
        do {
            try secrets.write(key)
            keySaveError = nil
        } catch {
            keySaveError = "Could not save the key in the Keychain; it is kept until muesli quits."
        }
        status = .unknown
        onChange?()
    }

    /// The meeting session saw a 401.
    func markUnauthorized() {
        status = .failed(GatewayError.unauthorized.userMessage)
    }

    func testConnection(using client: GatewayClient) async {
        guard let config else {
            status = .failed(configurationProblem ?? GatewayError.notConfigured.userMessage)
            return
        }
        status = .testing
        do {
            let health = try await client.health(config: config)
            // The user may have edited the fields while the request ran.
            guard self.config == config else { return }
            status = .ok(upstream: health.upstream)
            onChange?()
        } catch let error as GatewayError {
            guard self.config == config else { return }
            status = .failed(error.userMessage)
        } catch {
            guard self.config == config else { return }
            status = .failed(error.localizedDescription)
        }
    }
}
