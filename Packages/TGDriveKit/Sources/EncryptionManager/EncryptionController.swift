import CryptoKit
import Foundation
import StorageManager
import TGDriveModels

/// Stored non-reversible verifier so the app can confirm a password without storing it in plaintext.
public struct PasswordVerifierRecord: Sendable, Codable, Equatable {
    public let saltBase64: String
    public let verifierHashBase64: String
    public let timeCost: UInt32
    public let memoryKiB: UInt32
    public let parallelism: UInt32

    public init(
        saltBase64: String,
        verifierHashBase64: String,
        timeCost: UInt32,
        memoryKiB: UInt32,
        parallelism: UInt32
    ) {
        self.saltBase64 = saltBase64
        self.verifierHashBase64 = verifierHashBase64
        self.timeCost = timeCost
        self.memoryKiB = memoryKiB
        self.parallelism = parallelism
    }
}

/// Manages per-account AES-256-GCM encryption configuration, password verification,
/// and ephemeral in-memory session unlocking without ever storing plaintext passwords on disk.
public actor EncryptionService {
    private let secretStore: SecureSecretStoring
    private var accountKey: String
    private var activePassword: String?
    private var enabledFlag: Bool
    private let kdfParameters: Argon2Parameters

    public init(
        secretStore: SecureSecretStoring,
        accountKey: String = "default",
        kdfParameters: Argon2Parameters = .standard
    ) {
        self.secretStore = secretStore
        self.accountKey = accountKey
        self.kdfParameters = kdfParameters
        self.enabledFlag = false
    }

    public func switchAccount(_ newAccountKey: String) {
        self.accountKey = newAccountKey
        self.activePassword = nil
        self.enabledFlag = UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey(for: newAccountKey))
    }

    public var isEncryptionEnabled: Bool {
        enabledFlag
    }

    public var hasConfiguredVerifier: Bool {
        (try? secretStore.getData(forKey: KeychainKey.encryptionVerifier(accountKey: accountKey))) != nil
    }

    public var isUnlockedForSession: Bool {
        activePassword != nil
    }

    /// Enables encryption with a newly chosen password. Stores ONLY a non-reversible Argon2id+SHA256
    /// verifier in Keychain (never the plaintext password) and retains the password in RAM for the session.
    public func enableEncryption(withPassword password: String) throws {
        guard password.count >= 6 else {
            throw TGDriveError.encryptionFailed("Пароль должен содержать минимум 6 символов.")
        }

        let salt = try Argon2KDF.generateRandomBytes(count: Argon2KDF.saltLength)
        let derivedKey = try Argon2KDF.deriveKey(password: password, salt: salt, parameters: kdfParameters)
        let verifierTag = derivedKey.withUnsafeBytes { raw in
            Data(SHA256.hash(data: Data("TGDrive-Verifier-v1:".utf8) + Data(raw)))
        }

        let record = PasswordVerifierRecord(
            saltBase64: salt.base64EncodedString(),
            verifierHashBase64: verifierTag.base64EncodedString(),
            timeCost: kdfParameters.timeCost,
            memoryKiB: kdfParameters.memoryKiB,
            parallelism: kdfParameters.parallelism
        )

        try secretStore.setCodable(record, forKey: KeychainKey.encryptionVerifier(accountKey: accountKey))
        self.activePassword = password
        self.enabledFlag = true
        UserDefaults.standard.set(true, forKey: Self.enabledDefaultsKey(for: accountKey))
        TGLog.info("Encryption", "AES-256-GCM encryption enabled for current account.")
    }

    /// Disables encryption for future uploads (existing encrypted cloud files still require their password to decrypt).
    public func disableEncryption() {
        self.enabledFlag = false
        self.activePassword = nil
        UserDefaults.standard.set(false, forKey: Self.enabledDefaultsKey(for: accountKey))
        TGLog.info("Encryption", "Encryption disabled for future uploads.")
    }

    /// Unlocks encryption for the current app session by verifying against the Keychain verifier.
    public func unlock(password: String) throws {
        guard !password.isEmpty else {
            throw TGDriveError.encryptionPasswordRequired
        }
        if let record = try secretStore.getCodable(
            PasswordVerifierRecord.self,
            forKey: KeychainKey.encryptionVerifier(accountKey: accountKey)
        ) {
            guard let salt = Data(base64Encoded: record.saltBase64),
                  let expectedHash = Data(base64Encoded: record.verifierHashBase64) else {
                throw TGDriveError.encryptionFailed("Corrupted verifier in Keychain")
            }
            let params = Argon2Parameters(
                timeCost: record.timeCost,
                memoryKiB: record.memoryKiB,
                parallelism: record.parallelism,
                outputLength: 32
            )
            let derived = try Argon2KDF.deriveKey(password: password, salt: salt, parameters: params)
            let computed = derived.withUnsafeBytes { raw in
                Data(SHA256.hash(data: Data("TGDrive-Verifier-v1:".utf8) + Data(raw)))
            }
            guard Argon2KDF.constantTimeEqual(computed, expectedHash) else {
                throw TGDriveError.invalidEncryptionPassword
            }
        }
        self.activePassword = password
    }

    public func lockSession() {
        self.activePassword = nil
    }

    public func clearAccountSecrets() {
        self.activePassword = nil
        self.enabledFlag = false
        try? secretStore.delete(forKey: KeychainKey.encryptionVerifier(accountKey: accountKey))
        UserDefaults.standard.removeObject(forKey: Self.enabledDefaultsKey(for: accountKey))
    }

    public func encryptFileIfEnabled(
        inputURL: URL,
        outputURL: URL,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) throws -> AESGCMStreamCipher.EncryptResult? {
        guard enabledFlag else { return nil }
        guard let password = activePassword, !password.isEmpty else {
            throw TGDriveError.encryptionPasswordRequired
        }
        return try AESGCMStreamCipher.encryptFile(
            at: inputURL,
            to: outputURL,
            password: password,
            argon2Parameters: kdfParameters,
            progress: progress
        )
    }

    public func decryptFile(
        inputURL: URL,
        outputURL: URL,
        explicitPassword: String? = nil,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) throws -> String {
        let password = explicitPassword ?? activePassword
        guard let password, !password.isEmpty else {
            throw TGDriveError.encryptionPasswordRequired
        }
        return try AESGCMStreamCipher.decryptFile(
            at: inputURL,
            to: outputURL,
            password: password,
            progress: progress
        )
    }

    private static func enabledDefaultsKey(for accountKey: String) -> String {
        "tgdrive.settings.\(accountKey).encryption_enabled"
    }
}
