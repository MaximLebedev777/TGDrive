import Foundation
import Security
import TGDriveModels

public protocol SecureSecretStoring: Sendable {
    func setData(_ data: Data, forKey key: String) throws
    func getData(forKey key: String) throws -> Data?
    func delete(forKey key: String) throws
}

public extension SecureSecretStoring {
    func setString(_ value: String, forKey key: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw TGDriveError.encryptionFailed("UTF-8 encoding failed")
        }
        try setData(data, forKey: key)
    }

    func getString(forKey key: String) throws -> String? {
        guard let data = try getData(forKey: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func setCodable<T: Encodable>(_ value: T, forKey key: String) throws {
        let data = try JSONEncoder().encode(value)
        try setData(data, forKey: key)
    }

    func getCodable<T: Decodable>(_ type: T.Type, forKey key: String) throws -> T? {
        guard let data = try getData(forKey: key) else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }
}

/// Canonical Keychain keys scoped globally or per Telegram user account.
public enum KeychainKey {
    public static let telegramApiId = "tgdrive.telegram.api_id"
    public static let telegramApiHash = "tgdrive.telegram.api_hash"
    public static let activeAccountId = "tgdrive.telegram.active_account_id"
    public static let localProxySecret = "tgdrive.proxy.mtproto_secret"

    public static func tdlibDatabaseKey(accountKey: String) -> String {
        "tgdrive.account.\(accountKey).tdlib_db_key"
    }

    public static func encryptionVerifier(accountKey: String) -> String {
        "tgdrive.account.\(accountKey).encryption_verifier"
    }

    public static func encryptionSessionKey(accountKey: String) -> String {
        "tgdrive.account.\(accountKey).encryption_session_key"
    }
}

/// iOS Keychain storage using kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly.
/// Intentionally omits custom kSecAttrAccessGroup so sideloaded builds (AltStore,
/// SideStore, TrollStore, personal certificates) work without custom entitlements.
public final class KeychainStore: SecureSecretStoring, @unchecked Sendable {
    private let service: String
    private let lock = NSLock()

    public init(service: String = "com.tgdrive.ios.keychain") {
        self.service = service
    }

    public func setData(_ data: Data, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var insertQuery = baseQuery
            insertQuery[kSecValueData as String] = data
            insertQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(insertQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw TGDriveError.encryptionFailed("Keychain write failed (OSStatus \(addStatus))")
            }
            return
        }

        throw TGDriveError.encryptionFailed("Keychain update failed (OSStatus \(updateStatus))")
    }

    public func getData(forKey key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw TGDriveError.encryptionFailed("Keychain read failed (OSStatus \(status))")
        }
        return item as? Data
    }

    public func delete(forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw TGDriveError.encryptionFailed("Keychain delete failed (OSStatus \(status))")
        }
    }

    /// Generates and persists a random 32-byte key if none exists yet.
    public func getOrCreateRandomKey(forKey key: String, byteCount: Int = 32) throws -> Data {
        if let existing = try getData(forKey: key), existing.count == byteCount {
            return existing
        }
        var bytes = Data(count: byteCount)
        let status = bytes.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, byteCount, ptr.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw TGDriveError.encryptionFailed("SecRandomCopyBytes failed (\(status))")
        }
        try setData(bytes, forKey: key)
        return bytes
    }
}

/// Thread-safe in-memory secret store for deterministic unit testing.
public final class InMemorySecretStore: SecureSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func setData(_ data: Data, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = data
    }

    public func getData(forKey key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func delete(forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }
}
