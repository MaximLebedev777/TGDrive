import ArchiveManager
import CloudDiscovery
import CryptoKit
import EncryptionManager
import Foundation
import MetadataDatabase
import ProxyManager
import StorageManager
import TelegramClient
import TGDriveModels
import XCTest

final class TGDriveUnitTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TGDriveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - 1. AES-256-GCM + Argon2id Streaming Encryption

    func testStreamingAESGCMEncryptDecryptRoundtrip() throws {
        let plainURL = tempDir.appendingPathComponent("sample.bin")
        let encryptedURL = tempDir.appendingPathComponent("sample.tgenc")
        let decryptedURL = tempDir.appendingPathComponent("sample.dec")

        // Multi-chunk file (> 3 chunks at 16 KiB chunk size)
        var payload = Data(count: 60_000)
        for i in 0..<payload.count {
            payload[i] = UInt8((i * 37 + 13) & 0xFF)
        }
        try payload.write(to: plainURL)
        let expectedSHA = StreamingHasher.sha256Hex(of: payload)

        let result = try AESGCMStreamCipher.encryptFile(
            at: plainURL,
            to: encryptedURL,
            password: "Correct-Horse-Battery-Staple!",
            argon2Parameters: .testing,
            chunkSize: 16_384
        )
        XCTAssertEqual(result.metadata.algorithm, EncryptionMetadata.currentAlgorithm)
        XCTAssertEqual(result.metadata.kdf, "Argon2id")
        XCTAssertGreaterThan(result.encryptedSize, Int64(payload.count))

        // Verify unique salt & nonce prefix across two encryptions of identical data
        let encryptedURL2 = tempDir.appendingPathComponent("sample2.tgenc")
        let result2 = try AESGCMStreamCipher.encryptFile(
            at: plainURL,
            to: encryptedURL2,
            password: "Correct-Horse-Battery-Staple!",
            argon2Parameters: .testing,
            chunkSize: 16_384
        )
        XCTAssertNotEqual(result.metadata.saltBase64, result2.metadata.saltBase64)
        XCTAssertNotEqual(result.metadata.noncePrefixBase64, result2.metadata.noncePrefixBase64)
        XCTAssertNotEqual(result.encryptedSHA256, result2.encryptedSHA256)

        // Decrypt with correct password
        let decryptedSHA = try AESGCMStreamCipher.decryptFile(
            at: encryptedURL,
            to: decryptedURL,
            password: "Correct-Horse-Battery-Staple!"
        )
        XCTAssertEqual(decryptedSHA, expectedSHA)
        XCTAssertEqual(try Data(contentsOf: decryptedURL), payload)

        // Wrong password must fail authentication cleanly and not leave decrypted output
        let wrongDecURL = tempDir.appendingPathComponent("wrong.dec")
        XCTAssertThrowsError(try AESGCMStreamCipher.decryptFile(
            at: encryptedURL,
            to: wrongDecURL,
            password: "Wrong-Password!"
        )) { error in
            XCTAssertEqual(error as? TGDriveError, .invalidEncryptionPassword)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: wrongDecURL.path))

        // Tampering a single byte of ciphertext must fail GCM authentication
        var tampered = try Data(contentsOf: encryptedURL)
        tampered[tampered.count - 20] ^= 0x01
        let tamperedURL = tempDir.appendingPathComponent("tampered.tgenc")
        try tampered.write(to: tamperedURL)
        XCTAssertThrowsError(try AESGCMStreamCipher.decryptFile(
            at: tamperedURL,
            to: wrongDecURL,
            password: "Correct-Horse-Battery-Staple!"
        ))
    }

    func testEncryptionServicePasswordVerifier() async throws {
        let store = InMemorySecretStore()
        let service = EncryptionService(secretStore: store, accountKey: "test-user", kdfParameters: .testing)
        try await service.enableEncryption(withPassword: "my-strong-vault-pass")
        let unlocked = await service.isUnlockedForSession
        XCTAssertTrue(unlocked)

        await service.lockSession()
        let unlockedAfterLock = await service.isUnlockedForSession
        XCTAssertFalse(unlockedAfterLock)

        do {
            try await service.unlock(password: "incorrect-pass")
            XCTFail("Expected invalidEncryptionPassword error")
        } catch let err as TGDriveError {
            XCTAssertEqual(err, .invalidEncryptionPassword)
        }

        try await service.unlock(password: "my-strong-vault-pass")
        let unlockedAgain = await service.isUnlockedForSession
        XCTAssertTrue(unlockedAgain)
    }

    // MARK: - 2. ZIP64 Streaming Multi-Volume Archiver & Path Traversal Defense

    func testZIP64MultiVolumeArchiveSplitAndExtract() throws {
        let sourceURL = tempDir.appendingPathComponent("IMG_4K_TEST.MOV")
        var rawVideo = Data(count: 350_000)
        for i in 0..<rawVideo.count {
            rawVideo[i] = UInt8((i * 17 + 7) & 0xFF)
        }
        try rawVideo.write(to: sourceURL)

        let volumesDir = tempDir.appendingPathComponent("volumes", isDirectory: true)
        let splitResult = try ZIP64StreamArchiver.archiveAndSplit(
            sourceFileURL: sourceURL,
            entryFilename: "IMG_4K_TEST.MOV",
            itemUUID: UUID().uuidString.lowercased(),
            outputDirectory: volumesDir,
            volumeSizeBytes: 100_000 // Forces 4 volumes
        )

        XCTAssertGreaterThanOrEqual(splitResult.parts.count, 4)
        XCTAssertEqual(splitResult.originalSize, Int64(rawVideo.count))
        XCTAssertEqual(splitResult.originalSHA256, StreamingHasher.sha256Hex(of: rawVideo))

        let extractDir = tempDir.appendingPathComponent("extracted", isDirectory: true)
        let (extractedURL, extractedSHA, extractedSize) = try ZIP64StreamArchiver.extractFromVolumes(
            volumeURLs: splitResult.parts.map(\.fileURL),
            destinationDirectory: extractDir,
            expectedOriginalSHA256: splitResult.originalSHA256
        )

        XCTAssertEqual(extractedURL.lastPathComponent, "IMG_4K_TEST.MOV")
        XCTAssertEqual(extractedSHA, splitResult.originalSHA256)
        XCTAssertEqual(extractedSize, Int64(rawVideo.count))
        XCTAssertEqual(try Data(contentsOf: extractedURL), rawVideo)
    }

    func testZIPPathTraversalDefense() {
        let dest = tempDir.appendingPathComponent("safe_out", isDirectory: true)
        let maliciousPaths = [
            "../escape.mov",
            "a/../../escape.mov",
            "/etc/passwd",
            "\\windows\\system32\\cmd.exe",
            "folder/sub\\evil.jpg",
            "C:evil.mp4",
            "normal\0.png"
        ]
        for path in maliciousPaths {
            XCTAssertThrowsError(
                try ZIP64StreamArchiver.safeExtractionURL(entryName: path, destinationDirectory: dest),
                "Path traversal was NOT rejected for: \(path)"
            )
        }
        XCTAssertNoThrow(try ZIP64StreamArchiver.safeExtractionURL(entryName: "IMG_1234.HEIC", destinationDirectory: dest))
    }

    // MARK: - 3. SQLite Metadata Database & Deduplication

    func testSQLiteMetadataDatabaseCRUDAndStats() async throws {
        let dbURL = tempDir.appendingPathComponent("metadata.sqlite")
        let db = try SQLiteMetadataDatabase(databaseURL: dbURL)

        let binding = CloudBinding(
            chatId: -1001234567890,
            supergroupId: 1234567890,
            cloudUUID: UUID().uuidString.lowercased(),
            title: "TGDrive",
            serviceMessageId: 42
        )
        try await db.saveCloudBinding(binding)
        let loadedBinding = try await db.fetchCloudBinding()
        XCTAssertEqual(loadedBinding?.cloudUUID, binding.cloudUUID)

        let uuid = UUID().uuidString.lowercased()
        let sha = String(repeating: "a", count: 64)
        let part = CloudPartRecord(
            itemUUID: uuid,
            partIndex: 1,
            filename: "IMG_0001.HEIC",
            plaintextSize: 4_500_000,
            uploadedSize: 4_500_000,
            plaintextSHA256: sha,
            uploadedSHA256: sha,
            telegramMessageId: 100,
            telegramFileId: 7,
            telegramRemoteUniqueId: "AgAD12345",
            isConfirmed: true
        )
        let item = CloudItemRecord(
            itemUUID: uuid,
            photoLocalId: "PHOTO-LOCAL-ID-1",
            mediaKind: .photo,
            originalFilename: "IMG_0001.HEIC",
            originalUTType: "public.heic",
            originalSize: 4_500_000,
            originalSHA256: sha,
            createdAt: Date(),
            uploadedAt: Date(),
            pixelWidth: 4032,
            pixelHeight: 3024,
            durationSeconds: 0,
            isArchived: false,
            isEncrypted: false,
            encryption: nil,
            manifestMessageId: 101,
            manifestRemoteUniqueId: "AgAD_MANIFEST",
            status: .synced,
            errorMessage: nil,
            localDeletedAt: nil,
            partCount: 1,
            totalUploadedBytes: 4_500_000,
            parts: [part]
        )

        try await db.upsertItem(item)

        let byLocalId = try await db.fetchSyncedItem(byPhotoLocalId: "PHOTO-LOCAL-ID-1")
        XCTAssertEqual(byLocalId?.itemUUID, uuid)
        XCTAssertTrue(byLocalId?.isFullyVerifiedSynced == true)

        let byHash = try await db.fetchSyncedItem(bySHA256: sha)
        XCTAssertEqual(byHash?.itemUUID, uuid)

        let stats = try await db.fetchStatsSummary()
        XCTAssertEqual(stats.syncedPhotosCount, 1)
        XCTAssertEqual(stats.syncedVideosCount, 0)
        XCTAssertEqual(stats.totalSyncedBytes, 4_500_000)

        let eligibleBefore = try await db.fetchItemsEligibleForFreeSpace()
        XCTAssertEqual(eligibleBefore.count, 1)

        try await db.markLocalDeleted(itemUUIDs: [uuid])
        let eligibleAfter = try await db.fetchItemsEligibleForFreeSpace()
        XCTAssertEqual(eligibleAfter.count, 0)
    }

    // MARK: - 4. Native tg-ws-proxy MTProto Obfuscated2 Handshake, Re-encryption & MsgSplitter

    func testMTProtoObfuscated2HandshakeAndReencryption() throws {
        let secretHex = try MTProtoObfuscated2.generateRandomSecretHex()
        let secret = try XCTUnwrap(MTProtoObfuscated2.decodeHex(secretHex))

        // Build a synthetic TDLib client->proxy obfuscated2 handshake targeting DC 4 (media = true -> dcIdx = -4)
        var clientInit = Data(count: 64)
        for i in 0..<64 { clientInit[i] = UInt8((i * 19 + 5) & 0xFF) }
        clientInit[0] = 0x11

        let prekey = Data(clientInit[8..<40])
        let iv = Data(clientInit[40..<56])
        let encKey = Data(SHA256.hash(data: prekey + secret))
        let clientEncStream = try AESCTRStream(key: encKey, iv: iv)

        var tailPlain = Data()
        tailPlain.append(MTProtoObfuscated2.protoTagIntermediate)
        var dcLE = Int16(-4).littleEndian
        withUnsafeBytes(of: &dcLE) { tailPlain.append(contentsOf: $0) }
        tailPlain.append(contentsOf: [0xAB, 0xCD])

        let encryptedFull = try clientEncStream.update(clientInit)
        for i in 0..<8 {
            let keystream = encryptedFull[56 + i] ^ clientInit[56 + i]
            clientInit[56 + i] = tailPlain[i] ^ keystream
        }

        // Parse with proxy
        let parsed = try XCTUnwrap(MTProtoObfuscated2.parseClientHandshake(handshake: clientInit, secret: secret))
        XCTAssertEqual(parsed.dcId, 4)
        XCTAssertTrue(parsed.isMedia)
        XCTAssertFalse(parsed.isTestDC)
        XCTAssertEqual(parsed.transportProtocol, .intermediate)

        // Build relay init and bidirectional re-encryption streams
        let relayInit = try MTProtoObfuscated2.generateRelayInit(
            transportProtocol: parsed.transportProtocol,
            dcId: parsed.dcId,
            isMedia: parsed.isMedia
        )
        let ctx = try MTProtoObfuscated2.buildReencryptContext(
            clientDecPrekeyAndIV: parsed.clientDecPrekeyAndIV,
            secret: secret,
            relayInit: relayInit
        )

        // Simulate client sending an MTProto intermediate payload (4-byte length + 8-byte body)
        var mtprotoPlain = Data([0x08, 0x00, 0x00, 0x00])
        mtprotoPlain.append(Data("TGDRIVE!".utf8))
        let clientWire = try clientEncStream.update(mtprotoPlain)

        // Proxy decrypts from client and re-encrypts for Telegram WS
        let recoveredPlain = try ctx.clientDecrypt.update(clientWire)
        XCTAssertEqual(recoveredPlain, mtprotoPlain)
        let telegramWire = try ctx.telegramEncrypt.update(recoveredPlain)

        // Verify Telegram server side decrypts identical plaintext using relayInit keys
        let tgServerDec = try AESCTRStream(
            key: Data(relayInit[8..<40]),
            iv: Data(relayInit[40..<56])
        )
        _ = try tgServerDec.update(Data(count: 64))
        let tgRecovered = try tgServerDec.update(telegramWire)
        XCTAssertEqual(tgRecovered, mtprotoPlain)

        // Test MsgSplitter splits two concatenated intermediate packets accurately
        let splitter = MTProtoMessageSplitter(transportProtocol: .intermediate)
        let twoPlain = mtprotoPlain + mtprotoPlain
        let twoCipher = Data(repeating: 0xAA, count: twoPlain.count)
        let frames = splitter.split(cipherChunk: twoCipher, plainChunk: twoPlain)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].count, 12)
        XCTAssertEqual(frames[1].count, 12)
    }

    // MARK: - 5. Cloud Service Marker, Manifest Verification & Log Redaction

    func testCloudServiceMarkerAndManifestValidation() throws {
        let marker = CloudServiceMarker()
        let formatted = marker.formatMessageText()
        XCTAssertTrue(formatted.hasPrefix("TGDrive service channel"))

        let parsed = try XCTUnwrap(CloudServiceMarker.parse(from: formatted))
        XCTAssertEqual(parsed.tgdriveUUID, marker.tgdriveUUID)

        // Spoofed channel message without valid UUID must be rejected
        XCTAssertNil(CloudServiceMarker.parse(from: "TGDrive service channel"))
        XCTAssertNil(CloudServiceMarker.parse(from: "Random message"))

        // Manifest validation
        let cloudUUID = marker.tgdriveUUID
        let sha = String(repeating: "b", count: 64)
        let validManifest = TGDriveManifest(
            cloudUUID: cloudUUID,
            itemUUID: UUID().uuidString.lowercased(),
            photoLocalId: nil,
            mediaKind: .video,
            originalFilename: "clip.mov",
            originalUTType: "com.apple.quicktime-movie",
            originalSize: 2_000_000_000,
            originalSHA256: sha,
            creationDate: Date(),
            pixelWidth: 3840,
            pixelHeight: 2160,
            durationSeconds: 120,
            isArchived: true,
            archiveFormat: "zip64-store",
            isEncrypted: false,
            encryption: nil,
            partCount: 2,
            parts: [
                TGDriveManifestPart(index: 1, filename: "clip.zip.001", plaintextSize: 1_000_000_000, uploadedSize: 1_000_000_000, plaintextSHA256: sha, uploadedSHA256: sha, telegramMessageId: 10, telegramRemoteUniqueId: "u1"),
                TGDriveManifestPart(index: 2, filename: "clip.zip.002", plaintextSize: 1_000_000_000, uploadedSize: 1_000_000_000, plaintextSHA256: sha, uploadedSHA256: sha, telegramMessageId: 11, telegramRemoteUniqueId: "u2")
            ]
        )
        XCTAssertTrue(validManifest.validate(expectedCloudUUID: cloudUUID))
        XCTAssertFalse(validManifest.validate(expectedCloudUUID: UUID().uuidString.lowercased()))

        // Redacting logger must strip API hash and passwords
        let rawLog = "api_hash=0123456789abcdef0123456789abcdef password=SuperSecret123 code=54321"
        let redacted = TGLog.redact(rawLog)
        XCTAssertFalse(redacted.contains("0123456789abcdef0123456789abcdef"))
        XCTAssertFalse(redacted.contains("SuperSecret123"))
        XCTAssertFalse(redacted.contains("54321"))
    }

    // MARK: - 6. English & Russian Localization Coverage

    func testLocalizationEnglishAndRussianBundles() {
        XCTAssertEqual(TGL10n.tr("home.sync_button", languageCode: "en"), "Sync Now")
        XCTAssertEqual(TGL10n.tr("home.sync_button", languageCode: "ru"), "Синхронизировать")

        XCTAssertEqual(TGL10n.tr("settings.language_row", languageCode: "en"), "App Language")
        XCTAssertEqual(TGL10n.tr("settings.language_row", languageCode: "ru"), "Язык приложения")

        XCTAssertEqual(TGL10n.tr("proxy.toggle_title", languageCode: "en"), "Enable Proxy")
        XCTAssertEqual(TGL10n.tr("proxy.toggle_title", languageCode: "ru"), "Включить прокси")

        // Regional codes and fallback normalization
        XCTAssertEqual(TGL10n.tr("tab.settings", languageCode: "ru-RU"), "Настройки")
        XCTAssertEqual(TGL10n.tr("tab.settings", languageCode: "en-GB"), "Settings")
        XCTAssertEqual(TGL10n.tr("tab.settings", languageCode: "de-DE"), "Settings")

        // Multi-argument %@ / %lld format strings on 64-bit platforms
        let enProxy = TGL10n.tr("proxy.running", languageCode: "en", arguments: ["127.0.0.1", Int64(14430), Int64(3)])
        XCTAssertEqual(enProxy, "Active (127.0.0.1:14430, conns: 3)")

        let ruProxy = TGL10n.tr("proxy.running", languageCode: "ru", arguments: ["127.0.0.1", Int64(14430), Int64(3)])
        XCTAssertEqual(ruProxy, "Активен (127.0.0.1:14430, соед.: 3)")

        let enFlood = TGL10n.tr("error.flood_wait", languageCode: "en", arguments: [Int64(42)])
        XCTAssertTrue(enFlood.contains("42"))
        let ruFlood = TGL10n.tr("error.flood_wait", languageCode: "ru", arguments: [Int64(42)])
        XCTAssertTrue(ruFlood.contains("42"))

        let enPart = TGL10n.tr("upload.stage.uploading_part", languageCode: "en", arguments: [Int64(2), Int64(5)])
        XCTAssertEqual(enPart, "Uploading part 2/5…")
        let ruPart = TGL10n.tr("upload.stage.uploading_part", languageCode: "ru", arguments: [Int64(2), Int64(5)])
        XCTAssertEqual(ruPart, "Загрузка части 2/5…")
    }
}
