import CryptoKit
import Foundation
import TGDriveModels

/// Constant-memory streaming AES-256-GCM file cipher (format TGDENC01).
///
/// Format layout:
/// - Header (69 bytes, authenticated as AAD on every chunk):
///   - [0..<8]   Magic ASCII: "TGDENC01"
///   - [8..<10]  Format version: UInt16 BE (1)
///   - [10]      KDF identifier: UInt8 (1 = Argon2id)
///   - [11..<15] Argon2 t_cost: UInt32 BE
///   - [15..<19] Argon2 m_cost (KiB): UInt32 BE
///   - [19..<23] Argon2 parallelism: UInt32 BE
///   - [23..<27] Plaintext chunk size: UInt32 BE (default 1 MiB)
///   - [27..<59] Random salt: 32 bytes (fresh per encrypted object)
///   - [59..<67] Random nonce prefix: 8 bytes (fresh per encrypted object)
///   - [67..<75] Original plaintext size: UInt64 BE  (total header = 75 bytes)
///
/// - Repeated chunks (chunkIndex = 0, 1, ...):
///   - Nonce (12 bytes): noncePrefix (8 bytes) || chunkIndex (UInt32 BE)
///   - AAD (80 bytes): header (75 bytes) || chunkIndex (UInt32 BE) || isFinalChunk (UInt8)
///   - Wire frame: [ciphertextLength: UInt32 BE][ciphertext][16-byte GCM tag]
///
/// Every object receives a fresh 32-byte Argon2id salt AND fresh 8-byte nonce prefix,
/// strictly guaranteeing that no (key, nonce) pair is ever reused.
public enum AESGCMStreamCipher {
    public static let magic = Data("TGDENC01".utf8) // 8 bytes
    public static let formatVersion: UInt16 = 1
    public static let kdfArgon2id: UInt8 = 1
    public static let headerByteCount = 75
    public static let defaultChunkSize: UInt32 = 1024 * 1024 // 1 MiB
    public static let gcmTagLength = 16

    public struct StreamHeader: Sendable, Equatable {
        public let version: UInt16
        public let kdfId: UInt8
        public let timeCost: UInt32
        public let memoryKiB: UInt32
        public let parallelism: UInt32
        public let chunkSize: UInt32
        public let salt: Data
        public let noncePrefix: Data
        public let plaintextSize: UInt64
        public let rawBytes: Data

        public func toEncryptionMetadata() -> EncryptionMetadata {
            EncryptionMetadata(
                algorithm: EncryptionMetadata.currentAlgorithm,
                kdf: EncryptionMetadata.currentKDF,
                argon2TimeCost: timeCost,
                argon2MemoryKiB: memoryKiB,
                argon2Parallelism: parallelism,
                chunkSize: chunkSize,
                saltBase64: salt.base64EncodedString(),
                noncePrefixBase64: noncePrefix.base64EncodedString(),
                plaintextSize: Int64(plaintextSize)
            )
        }
    }

    public struct EncryptResult: Sendable {
        public let metadata: EncryptionMetadata
        public let encryptedSize: Int64
        public let encryptedSHA256: String
    }

    /// Streams plaintext from `inputURL`, encrypts chunk-by-chunk with AES-256-GCM, and writes to `outputURL`.
    public static func encryptFile(
        at inputURL: URL,
        to outputURL: URL,
        password: String,
        argon2Parameters: Argon2Parameters = .standard,
        chunkSize: UInt32 = defaultChunkSize,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) throws -> EncryptResult {
        guard chunkSize >= 4096 && chunkSize <= 16 * 1024 * 1024 else {
            throw TGDriveError.encryptionFailed("Invalid chunk size \(chunkSize)")
        }

        let plaintextSize = try StreamingHasher.fileSize(at: inputURL)
        let salt = try Argon2KDF.generateRandomBytes(count: Argon2KDF.saltLength)
        let noncePrefix = try Argon2KDF.generateRandomBytes(count: 8)

        let key = try Argon2KDF.deriveKey(password: password, salt: salt, parameters: argon2Parameters)

        let headerBytes = encodeHeader(
            version: formatVersion,
            kdfId: kdfArgon2id,
            params: argon2Parameters,
            chunkSize: chunkSize,
            salt: salt,
            noncePrefix: noncePrefix,
            plaintextSize: UInt64(max(0, plaintextSize))
        )

        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }
        fm.createFile(atPath: outputURL.path, contents: nil, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ])

        let reader = try FileHandle(forReadingFrom: inputURL)
        let writer = try FileHandle(forWritingTo: outputURL)
        defer {
            try? reader.close()
            try? writer.close()
        }

        var outputHasher = SHA256()
        var totalWritten: Int64 = 0

        try writer.write(contentsOf: headerBytes)
        outputHasher.update(data: headerBytes)
        totalWritten += Int64(headerBytes.count)

        var chunkIndex: UInt32 = 0
        var bytesReadSoFar: Int64 = 0

        if plaintextSize == 0 {
            // Emit one authenticated empty final chunk so zero-byte files still verify cleanly.
            let frame = try sealChunk(
                plaintext: Data(),
                key: key,
                headerBytes: headerBytes,
                noncePrefix: noncePrefix,
                chunkIndex: 0,
                isFinal: true
            )
            try writer.write(contentsOf: frame)
            outputHasher.update(data: frame)
            totalWritten += Int64(frame.count)
        } else {
            while bytesReadSoFar < plaintextSize {
                try Task.checkCancellation()
                let chunkData: Data = try autoreleasepool {
                    guard let data = try reader.read(upToCount: Int(chunkSize)), !data.isEmpty else {
                        throw TGDriveError.encryptionFailed("Unexpected EOF while encrypting file")
                    }
                    return data
                }

                bytesReadSoFar += Int64(chunkData.count)
                let isFinal = bytesReadSoFar >= plaintextSize

                let frame = try autoreleasepool {
                    try sealChunk(
                        plaintext: chunkData,
                        key: key,
                        headerBytes: headerBytes,
                        noncePrefix: noncePrefix,
                        chunkIndex: chunkIndex,
                        isFinal: isFinal
                    )
                }

                try writer.write(contentsOf: frame)
                outputHasher.update(data: frame)
                totalWritten += Int64(frame.count)

                if chunkIndex == UInt32.max && !isFinal {
                    throw TGDriveError.encryptionFailed("File exceeds maximum chunk counter")
                }
                chunkIndex &+= 1
                progress?(bytesReadSoFar, plaintextSize)
            }
        }

        try writer.synchronize()
        let digest = outputHasher.finalize().map { String(format: "%02x", $0) }.joined()

        let metadata = EncryptionMetadata(
            algorithm: EncryptionMetadata.currentAlgorithm,
            kdf: EncryptionMetadata.currentKDF,
            argon2TimeCost: argon2Parameters.timeCost,
            argon2MemoryKiB: argon2Parameters.memoryKiB,
            argon2Parallelism: argon2Parameters.parallelism,
            chunkSize: chunkSize,
            saltBase64: salt.base64EncodedString(),
            noncePrefixBase64: noncePrefix.base64EncodedString(),
            plaintextSize: plaintextSize
        )

        return EncryptResult(metadata: metadata, encryptedSize: totalWritten, encryptedSHA256: digest)
    }

    /// Streams ciphertext from `inputURL`, verifies every chunk's AES-256-GCM tag and AAD,
    /// and writes verified plaintext to `outputURL`. Deletes `outputURL` on authentication failure.
    public static func decryptFile(
        at inputURL: URL,
        to outputURL: URL,
        password: String,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) throws -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }
        fm.createFile(atPath: outputURL.path, contents: nil, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ])

        do {
            let reader = try FileHandle(forReadingFrom: inputURL)
            let writer = try FileHandle(forWritingTo: outputURL)
            defer {
                try? reader.close()
                try? writer.close()
            }

            guard let headerBytes = try reader.read(upToCount: headerByteCount),
                  headerBytes.count == headerByteCount else {
                throw TGDriveError.encryptionFailed("Encrypted file header is truncated")
            }

            let header = try decodeHeader(headerBytes)
            let params = Argon2Parameters(
                timeCost: header.timeCost,
                memoryKiB: header.memoryKiB,
                parallelism: header.parallelism,
                outputLength: 32
            )
            let key = try Argon2KDF.deriveKey(password: password, salt: header.salt, parameters: params)

            var plainHasher = SHA256()
            var totalPlaintextWritten: UInt64 = 0
            var chunkIndex: UInt32 = 0
            var reachedFinalChunk = false

            while !reachedFinalChunk {
                try Task.checkCancellation()
                guard let lenData = try reader.read(upToCount: 4), lenData.count == 4 else {
                    throw TGDriveError.invalidEncryptionPassword
                }
                let cipherLen = readUInt32BE(lenData, at: 0)
                guard cipherLen <= header.chunkSize else {
                    throw TGDriveError.invalidEncryptionPassword
                }

                let cipherData: Data
                if cipherLen > 0 {
                    guard let readCipher = try reader.read(upToCount: Int(cipherLen)),
                          readCipher.count == Int(cipherLen) else {
                        throw TGDriveError.invalidEncryptionPassword
                    }
                    cipherData = readCipher
                } else {
                    cipherData = Data()
                }

                guard let tagData = try reader.read(upToCount: gcmTagLength),
                      tagData.count == gcmTagLength else {
                    throw TGDriveError.invalidEncryptionPassword
                }

                let expectedRemaining = header.plaintextSize &- totalPlaintextWritten
                let isFinal = UInt64(cipherLen) == expectedRemaining

                let plaintext: Data = try autoreleasepool {
                    let nonce = try makeChunkNonce(prefix: header.noncePrefix, chunkIndex: chunkIndex)
                    let aad = makeChunkAAD(headerBytes: headerBytes, chunkIndex: chunkIndex, isFinal: isFinal)
                    do {
                        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: cipherData, tag: tagData)
                        return try AES.GCM.open(box, using: key, authenticating: aad)
                    } catch {
                        throw TGDriveError.invalidEncryptionPassword
                    }
                }

                if !plaintext.isEmpty {
                    try writer.write(contentsOf: plaintext)
                    plainHasher.update(data: plaintext)
                }
                totalPlaintextWritten += UInt64(plaintext.count)
                chunkIndex &+= 1
                reachedFinalChunk = isFinal
                progress?(Int64(totalPlaintextWritten), Int64(header.plaintextSize))
            }

            // Reject trailing unauthenticated bytes after final chunk
            if let trailing = try reader.read(upToCount: 1), !trailing.isEmpty {
                throw TGDriveError.invalidEncryptionPassword
            }

            guard totalPlaintextWritten == header.plaintextSize else {
                throw TGDriveError.invalidEncryptionPassword
            }

            try writer.synchronize()
            return plainHasher.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            try? fm.removeItem(at: outputURL)
            throw error
        }
    }

    /// Reads and validates the header of an encrypted TGDrive file without decrypting.
    public static func inspectHeader(at url: URL) throws -> StreamHeader {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        guard let bytes = try reader.read(upToCount: headerByteCount),
              bytes.count == headerByteCount else {
            throw TGDriveError.encryptionFailed("File is not a valid TGDrive encrypted payload")
        }
        return try decodeHeader(bytes)
    }

    // MARK: - Internal Framing Helpers

    private static func sealChunk(
        plaintext: Data,
        key: SymmetricKey,
        headerBytes: Data,
        noncePrefix: Data,
        chunkIndex: UInt32,
        isFinal: Bool
    ) throws -> Data {
        let nonce = try makeChunkNonce(prefix: noncePrefix, chunkIndex: chunkIndex)
        let aad = makeChunkAAD(headerBytes: headerBytes, chunkIndex: chunkIndex, isFinal: isFinal)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)

        var frame = Data(capacity: 4 + sealed.ciphertext.count + gcmTagLength)
        appendUInt32BE(&frame, UInt32(sealed.ciphertext.count))
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)
        return frame
    }

    private static func makeChunkNonce(prefix: Data, chunkIndex: UInt32) throws -> AES.GCM.Nonce {
        var nonceData = Data(capacity: 12)
        nonceData.append(prefix)
        appendUInt32BE(&nonceData, chunkIndex)
        return try AES.GCM.Nonce(data: nonceData)
    }

    private static func makeChunkAAD(headerBytes: Data, chunkIndex: UInt32, isFinal: Bool) -> Data {
        var aad = Data(capacity: headerBytes.count + 5)
        aad.append(headerBytes)
        appendUInt32BE(&aad, chunkIndex)
        aad.append(isFinal ? 1 : 0)
        return aad
    }

    private static func encodeHeader(
        version: UInt16,
        kdfId: UInt8,
        params: Argon2Parameters,
        chunkSize: UInt32,
        salt: Data,
        noncePrefix: Data,
        plaintextSize: UInt64
    ) -> Data {
        var data = Data(capacity: headerByteCount)
        data.append(magic)
        appendUInt16BE(&data, version)
        data.append(kdfId)
        appendUInt32BE(&data, params.timeCost)
        appendUInt32BE(&data, params.memoryKiB)
        appendUInt32BE(&data, params.parallelism)
        appendUInt32BE(&data, chunkSize)
        data.append(salt)
        data.append(noncePrefix)
        appendUInt64BE(&data, plaintextSize)
        return data
    }

    private static func decodeHeader(_ data: Data) throws -> StreamHeader {
        guard data.count == headerByteCount else {
            throw TGDriveError.encryptionFailed("Invalid encrypted header size")
        }
        guard data.prefix(8) == magic else {
            throw TGDriveError.encryptionFailed("Unrecognized encrypted file magic")
        }
        let version = readUInt16BE(data, at: 8)
        guard version == formatVersion else {
            throw TGDriveError.encryptionFailed("Unsupported encryption format version \(version)")
        }
        let kdfId = data[10]
        guard kdfId == kdfArgon2id else {
            throw TGDriveError.encryptionFailed("Unsupported KDF id \(kdfId)")
        }
        let timeCost = readUInt32BE(data, at: 11)
        let memoryKiB = readUInt32BE(data, at: 15)
        let parallelism = readUInt32BE(data, at: 19)
        let chunkSize = readUInt32BE(data, at: 23)
        let salt = Data(data[27..<59])
        let noncePrefix = Data(data[59..<67])
        let plaintextSize = readUInt64BE(data, at: 67)

        // Bound Argon2 parameters to avoid memory DoS on untrusted files from channel
        guard timeCost >= 1 && timeCost <= 16,
              memoryKiB >= 1024 && memoryKiB <= 524_288,
              parallelism >= 1 && parallelism <= 8,
              chunkSize >= 4096 && chunkSize <= 16 * 1024 * 1024 else {
            throw TGDriveError.encryptionFailed("Unsafe Argon2 or chunk parameters in encrypted header")
        }

        return StreamHeader(
            version: version,
            kdfId: kdfId,
            timeCost: timeCost,
            memoryKiB: memoryKiB,
            parallelism: parallelism,
            chunkSize: chunkSize,
            salt: salt,
            noncePrefix: noncePrefix,
            plaintextSize: plaintextSize,
            rawBytes: data
        )
    }

    private static func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64BE(_ data: inout Data, _ value: UInt64) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        let start = data.startIndex + offset
        return (UInt16(data[start]) << 8) | UInt16(data[start + 1])
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        let start = data.startIndex + offset
        return (UInt32(data[start]) << 24)
            | (UInt32(data[start + 1]) << 16)
            | (UInt32(data[start + 2]) << 8)
            | UInt32(data[start + 3])
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        let high = UInt64(readUInt32BE(data, at: offset))
        let low = UInt64(readUInt32BE(data, at: offset + 4))
        return (high << 32) | low
    }
}
