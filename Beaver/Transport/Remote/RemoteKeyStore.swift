//
//  RemoteKeyStore.swift
//  Beaver
//
//  D101: the key a TV gave Beaver when a person accepted its pairing
//  prompt. It controls the TV, so it lives in the Keychain.
//

import Foundation
import Security
import Synchronization

/// What a paired TV needs next time: its client key and, once it travelled
/// over TLS, the SHA-256 of the TV's certificate (trust on first use).
public struct RemoteCredential: Codable, Sendable, Equatable {
    public var driver: String
    public var clientKey: String
    public var certSHA256: String?

    public init(driver: String, clientKey: String, certSHA256: String? = nil) {
        self.driver = driver; self.clientKey = clientKey; self.certSHA256 = certSHA256
    }
}

/// Credentials by TV address. A store that fails reads as "not paired", never a crash.
// ponytail: keyed by address; a TV whose IP changes is paired again.
public protocol RemoteKeyStore: Sendable {
    func load(_ host: String) -> RemoteCredential?
    func save(_ credential: RemoteCredential, for host: String)
    func remove(_ host: String)
    func hosts() -> [String]
}

/// For tests: forgets everything when it goes.
public final class MemoryRemoteKeyStore: RemoteKeyStore {
    private let credentials = Mutex<[String: RemoteCredential]>([:])

    public init() {}

    public func load(_ host: String) -> RemoteCredential? { credentials.withLock { $0[host] } }
    public func save(_ credential: RemoteCredential, for host: String) { credentials.withLock { $0[host] = credential } }
    public func remove(_ host: String) { _ = credentials.withLock { $0.removeValue(forKey: host) } }
    public func hosts() -> [String] { credentials.withLock { $0.keys.sorted() } }
}

/// Generic passwords: service "<bundle id>.tv-remote", account = host, value = the credential as JSON.
public struct KeychainRemoteKeyStore: RemoteKeyStore {
    private let service: String

    public init() {
        service = (Bundle.main.bundleIdentifier ?? "com.applicaster.LoggerNext") + ".tv-remote"
    }

    private func query(_ host: String? = nil) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let host { query[kSecAttrAccount as String] = host }
        return query
    }

    public func load(_ host: String) -> RemoteCredential? {
        var query = query(host)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(RemoteCredential.self, from: data)
    }

    public func save(_ credential: RemoteCredential, for host: String) {
        guard let data = try? JSONEncoder().encode(credential) else { return }
        let status = SecItemUpdate(query(host) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return }
        var item = query(host)
        item[kSecValueData as String] = data
        _ = SecItemAdd(item as CFDictionary, nil)
    }

    public func remove(_ host: String) {
        _ = SecItemDelete(query(host) as CFDictionary)
    }

    public func hosts() -> [String] {
        var query = query()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }
}
