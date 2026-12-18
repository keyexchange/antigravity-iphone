// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import Foundation

#if canImport(Security)
    import Security
#endif

/// A paired bridge. Its token lives in a `TokenStore`, never in UserDefaults.
public struct BridgeEndpoint: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var url: URL

    public init(id: UUID, name: String, url: URL) {
        self.id = id
        self.name = name
        self.url = url
    }
}

/// Where bridge tokens are kept.
public protocol TokenStore: Sendable {
    func save(token: String, for id: UUID) throws
    func token(for id: UUID) -> String?
    func delete(for id: UUID)
}

#if canImport(Security)
    /// Tokens in the Keychain: available after first unlock so a reconnect in
    /// the background works, and never synced off this device.
    public struct KeychainTokenStore: TokenStore {
        private let service = "dev.agm.AntigravityMobile.bridge-token"

        public init() {}

        private func base(_ id: UUID) -> [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: id.uuidString,
            ]
        }

        public func save(token: String, for id: UUID) throws {
            SecItemDelete(base(id) as CFDictionary)
            var add = base(id)
            add[kSecValueData as String] = Data(token.utf8)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainError(status: status) }
        }

        public func token(for id: UUID) -> String? {
            var query = base(id)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }

        public func delete(for id: UUID) {
            SecItemDelete(base(id) as CFDictionary)
        }
    }

    public struct KeychainError: Error, LocalizedError {
        public var status: OSStatus
        public var errorDescription: String? { "Could not save the token to the Keychain (status \(status))." }
    }
#endif

/// Tokens in memory, for tests and previews.
public final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [UUID: String] = [:]

    public init() {}

    public func save(token: String, for id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        tokens[id] = token
    }

    public func token(for id: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return tokens[id]
    }

    public func delete(for id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        tokens[id] = nil
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return tokens.count
    }
}

/// Persists the list of paired bridges.
@MainActor
public final class EndpointStore {
    private let defaults: UserDefaults
    private let key = "agm.endpoints.v1"
    private let activeKey = "agm.activeEndpoint.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> [BridgeEndpoint] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([BridgeEndpoint].self, from: data)) ?? []
    }

    public func save(_ endpoints: [BridgeEndpoint]) {
        if let data = try? JSONEncoder().encode(endpoints) { defaults.set(data, forKey: key) }
    }

    public var activeID: UUID? {
        get { defaults.string(forKey: activeKey).flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: activeKey) }
    }
}
