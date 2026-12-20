import argon2
import CryptoKit
import Foundation
import Security
import TGDriveModels

/// Argon2id parameters tuned for strong security while remaining responsive within iOS memory limits.
public struct Argon2Parameters: Sendable, Codable, Equatable {
    /// Iterations (t_cost)
    public let timeCost: UInt32
    /// Memory cost in KiB (m_cost). 65536 KiB = 64 MiB (OWASP recommended minimum for Argon2id).
    public let memoryKiB: UInt32
    /// Lanes / threads
    public let parallelism: UInt32
    /// Output key length in bytes (32 bytes = 256-bit AES key)
    public let outputLength: Int

    public init(
        timeCost: UInt32 = 3,
        memoryKiB: UInt32 = 65_536,
        parallelism: UInt32 = 2,
        outputLength: Int = 32
    ) {
        self.timeCost = timeCost
        self.memoryKiB = memoryKiB
        self.parallelism = parallelism
        self.outputLength = outputLength
    }

    public static let standard = Argon2Parameters(
        timeCost: 3,
        memoryKiB: 65_536,
        parallelism: 2,
        outputLength: 32
    )

    /// Lighter parameters intended exclusively for fast unit tests.
    public static let testing = Argon2Parameters(
        timeCost: 2,
        memoryKiB: 8_192,
        parallelism: 1,
        outputLength: 32
    )
}

/// Cryptographic key derivation using the official PHC reference Argon2id C implementation.
public enum Argon2KDF {
    public static let saltLength = 32

    public static func generateRandomBytes(count: Int) throws -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, count, ptr.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw TGDriveError.encryptionFailed("CSPRNG failure (OSStatus \(status))")
        }
        return data
    }

    public static func deriveKey(
        password: String,
        salt: Data,
        parameters: Argon2Parameters = .standard
    ) throws -> SymmetricKey {
        guard !password.isEmpty else {
            throw TGDriveError.encryptionPasswordRequired
        }
        guard salt.count >= 8 else {
            throw TGDriveError.encryptionFailed("Argon2id salt must be at least 8 bytes")
        }

        var passwordBytes = Array(password.utf8)
        defer {
            // Wipe transient UTF-8 password buffer
            for i in passwordBytes.indices {
                passwordBytes[i] = 0
            }
        }

        var output = [UInt8](repeating: 0, count: parameters.outputLength)
        defer {
            for i in output.indices {
                output[i] = 0
            }
        }

        let rc: Int32 = passwordBytes.withUnsafeBytes { pwdPtr in
            salt.withUnsafeBytes { saltPtr in
                output.withUnsafeMutableBytes { outPtr in
                    argon2id_hash_raw(
                        parameters.timeCost,
                        parameters.memoryKiB,
                        parameters.parallelism,
                        pwdPtr.baseAddress,
                        pwdPtr.count,
                        saltPtr.baseAddress,
                        saltPtr.count,
                        outPtr.baseAddress,
                        outPtr.count
                    )
                }
            }
        }

        guard rc == 0 else {
            let reason = argon2_error_message(rc).map { String(cString: $0) } ?? "code \(rc)"
            throw TGDriveError.encryptionFailed("Argon2id key derivation failed: \(reason)")
        }

        return SymmetricKey(data: output)
    }

    /// Constant-time byte comparison to prevent timing side channels when checking verifiers.
    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }
}
