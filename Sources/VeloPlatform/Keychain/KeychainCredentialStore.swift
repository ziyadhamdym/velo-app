import Foundation
import os
import Security
#if canImport(VeloDomain)
import VeloDomain
#endif

public protocol CredentialStoreProtocol: Sendable {
    func saveSecret(_ data: Data, forKey key: String) throws
    func loadSecret(forKey key: String) throws -> Data?
    func deleteSecret(forKey key: String) throws
}

extension CredentialStoreProtocol {
    public func saveCodable<T: Encodable>(_ value: T, forKey key: String) throws {
        let data = try JSONEncoder().encode(value)
        try saveSecret(data, forKey: key)
    }

    public func loadCodable<T: Decodable>(_ type: T.Type, forKey key: String) throws -> T? {
        guard let data = try loadSecret(forKey: key) else { return nil }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// Native macOS Keychain storage for OAuth tokens, owner API keys, and sensitive resumable upload session URIs.
/// Never writes credentials to plaintext files or UserDefaults.
public final class KeychainCredentialStore: CredentialStoreProtocol, Sendable {
    private let serviceName: String

    public init(serviceName: String = "\(ProductIdentity.default.bundleIdentifier).credentials") {
        self.serviceName = serviceName
    }

    public func saveSecret(_ data: Data, forKey key: String) throws {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            for (k, v) in attributesToUpdate { addQuery[k] = v }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw VeloError.keychainFailure(status: addStatus)
            }
            return
        }
        throw VeloError.keychainFailure(status: updateStatus)
    }

    public func loadSecret(forKey key: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw VeloError.keychainFailure(status: status)
        }
        return result as? Data
    }

    public func deleteSecret(forKey key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw VeloError.keychainFailure(status: status)
        }
    }
}

/// Deterministic in-memory credential store for automated unit & integration tests.
public final class InMemoryCredentialStore: CredentialStoreProtocol, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])

    public init() {}

    public func saveSecret(_ data: Data, forKey key: String) throws {
        lock.withLock { $0[key] = data }
    }

    public func loadSecret(forKey key: String) throws -> Data? {
        lock.withLock { $0[key] }
    }

    public func deleteSecret(forKey key: String) throws {
        _ = lock.withLock { $0.removeValue(forKey: key) }
    }
}
