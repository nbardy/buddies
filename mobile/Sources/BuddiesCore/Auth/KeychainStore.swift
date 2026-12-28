import Foundation
import os
import Security

/// A persisted connection profile for a Buddies server.
public struct ServerProfile: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var baseURL: URL
    public var token: String?
    public var cookieHeader: String?
    public var lastConnectedAt: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        baseURL: URL,
        token: String? = nil,
        cookieHeader: String? = nil,
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.token = token
        self.cookieHeader = cookieHeader
        self.lastConnectedAt = lastConnectedAt
    }

    public var displayHost: String {
        guard let host = baseURL.host else { return baseURL.absoluteString }
        if let port = baseURL.port {
            return "\(host):\(port)"
        }
        return host
    }
}

/// Errors thrown by `KeychainStore`.
public enum KeychainError: Error, LocalizedError, Sendable, Equatable {
    case unexpectedStatus(OSStatus)
    case invalidData
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))."
        case .invalidData:
            return "Stored credential data could not be decoded."
        case .encodingFailed(let reason):
            return "Failed to encode credential data: \(reason)"
        }
    }
}

/// Persistence interface for server profiles and credentials.
public protocol CredentialStoring: Sendable {
    func loadProfiles() throws -> [ServerProfile]
    func saveProfiles(_ profiles: [ServerProfile]) throws
    func activeProfileId() throws -> UUID?
    func setActiveProfileId(_ id: UUID?) throws
    func clearAll() throws
}

/// Apple Keychain-backed credential store using `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
public final class KeychainStore: CredentialStoring, Sendable {
    private static let profilesAccount = "server_profiles"
    private static let activeProfileAccount = "active_profile_id"

    public let service: String
    public let accessGroup: String?

    public init(
        service: String = "com.buddies.mobile.credentials",
        accessGroup: String? = nil
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func loadProfiles() throws -> [ServerProfile] {
        guard let data = try readItem(account: Self.profilesAccount) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode([ServerProfile].self, from: data)
        } catch {
            throw KeychainError.invalidData
        }
    }

    public func saveProfiles(_ profiles: [ServerProfile]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data: Data
        do {
            data = try encoder.encode(profiles)
        } catch {
            throw KeychainError.encodingFailed(error.localizedDescription)
        }
        try upsertItem(data, account: Self.profilesAccount)
    }

    public func activeProfileId() throws -> UUID? {
        guard let data = try readItem(account: Self.activeProfileAccount) else {
            return nil
        }
        guard let string = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return UUID(uuidString: string)
    }

    public func setActiveProfileId(_ id: UUID?) throws {
        guard let id else {
            try deleteItem(account: Self.activeProfileAccount)
            return
        }
        guard let data = id.uuidString.data(using: .utf8) else {
            throw KeychainError.encodingFailed("Unable to encode UUID as UTF-8.")
        }
        try upsertItem(data, account: Self.activeProfileAccount)
    }

    public func clearAll() throws {
        try deleteItem(account: Self.profilesAccount)
        try deleteItem(account: Self.activeProfileAccount)
    }

    // MARK: - Keychain Operations

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func readItem(account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else {
                throw KeychainError.invalidData
            }
            return data
        case errSecItemNotFound:
            return nil
        #if targetEnvironment(simulator)
        case errSecMissingEntitlement:
            return UserDefaults.standard.data(forKey: simulatorFallbackKey(account: account))
        #endif
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    private func upsertItem(_ data: Data, account: String) throws {
        let query = baseQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        #if targetEnvironment(simulator)
        if updateStatus == errSecMissingEntitlement {
            UserDefaults.standard.set(data, forKey: simulatorFallbackKey(account: account))
            return
        }
        #endif
        if updateStatus != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        #if targetEnvironment(simulator)
        if addStatus == errSecMissingEntitlement {
            UserDefaults.standard.set(data, forKey: simulatorFallbackKey(account: account))
            return
        }
        #endif
        guard addStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(addStatus)
        }
    }

    private func deleteItem(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        #if targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            UserDefaults.standard.removeObject(forKey: simulatorFallbackKey(account: account))
            return
        }
        #endif
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    #if targetEnvironment(simulator)
    private func simulatorFallbackKey(account: String) -> String {
        "\(service).simulator_fallback.\(account)"
    }
    #endif
}

/// Thread-safe in-memory credential store for unit tests and previews.
public final class InMemoryCredentialStore: CredentialStoring, Sendable {
    private struct State: Sendable {
        var profiles: [ServerProfile] = []
        var activeProfileId: UUID?
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(profiles: [ServerProfile] = [], activeProfileId: UUID? = nil) {
        self.state = OSAllocatedUnfairLock(
            initialState: State(profiles: profiles, activeProfileId: activeProfileId)
        )
    }

    public func loadProfiles() throws -> [ServerProfile] {
        state.withLock { $0.profiles }
    }

    public func saveProfiles(_ profiles: [ServerProfile]) throws {
        state.withLock { $0.profiles = profiles }
    }

    public func activeProfileId() throws -> UUID? {
        state.withLock { $0.activeProfileId }
    }

    public func setActiveProfileId(_ id: UUID?) throws {
        state.withLock { $0.activeProfileId = id }
    }

    public func clearAll() throws {
        state.withLock {
            $0.profiles = []
            $0.activeProfileId = nil
        }
    }
}
