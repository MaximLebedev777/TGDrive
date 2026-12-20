import ArchiveManager
import EncryptionManager
import Foundation
import MetadataDatabase
import StorageManager
import TelegramClient
import TGDriveModels

public struct UploadAssetRequest: Sendable {
    public let itemUUID: String
    public let photoLocalId: String
    public let mediaKind: MediaKind
    public let originalFilename: String
    public let originalUTType: String
    public let creationDate: Date?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let durationSeconds: Double
    public let exportedFileURL: URL

    public init(
        itemUUID: String = UUID().uuidString.lowercased(),
        photoLocalId: String,
        mediaKind: MediaKind,
        originalFilename: String,
        originalUTType: String,
        creationDate: Date?,
        pixelWidth: Int,
        pixelHeight: Int,
        durationSeconds: Double,
        exportedFileURL: URL
    ) {
        self.itemUUID = itemUUID
        self.photoLocalId = photoLocalId
        self.mediaKind = mediaKind
        self.originalFilename = originalFilename
        self.originalUTType = originalUTType
        self.creationDate = creationDate
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.exportedFileURL = exportedFileURL
    }
}

public struct UploadStageUpdate: Sendable {
    public let stage: String
    public let fraction: Double
}

/// Manages single-file lossless photo uploads and multi-volume ZIP64 huge-video uploads,
/// optional pre-upload AES-256-GCM encryption, FloodWait/network retry, and manifest publishing.
public actor UploadManager {
    /// Videos above 1 GiB (or exceeding dynamic Telegram limits) are automatically ZIP64-archived and split.
    public static let defaultVideoSplitThresholdBytes: Int64 = ZIP64StreamArchiver.defaultVolumeSizeBytes
    private static let telegramSafetyHeadroomBytes: Int64 = 32 * 1024 * 1024 // 32 MiB margin below hard API cap

    private let telegramClient: any TelegramClientProtocol
    private let directoryManager: AccountDirectoryManager
    private let encryptionService: EncryptionService
    private let maxRetriesPerPart: Int

    public init(
        telegramClient: any TelegramClientProtocol,
        directoryManager: AccountDirectoryManager,
        encryptionService: EncryptionService,
        maxRetriesPerPart: Int = 4
    ) {
        self.telegramClient = telegramClient
        self.directoryManager = directoryManager
        self.encryptionService = encryptionService
        self.maxRetriesPerPart = maxRetriesPerPart
    }

    /// Uploads one exported media file to the bound TGDrive cloud channel.
    /// Guarantees:
    /// - Sent strictly as a Telegram Document (zero compression).
    /// - Huge videos packaged into ZIP64 Store and split into ~1 GiB parts (respecting live Telegram limits).
    /// - Encrypted with AES-256-GCM BEFORE Telegram upload if encryption is active.
    /// - Publishes verifiable `.tgdrive.manifest.json` after all parts succeed.
    /// - Never returns `.synced` unless Telegram confirms EVERY part and manifest.
    public func uploadExportedAsset(
        request: UploadAssetRequest,
        binding: CloudBinding,
        accountKey: String,
        database: SQLiteMetadataDatabase,
        onStage: (@Sendable (UploadStageUpdate) -> Void)? = nil
    ) async throws -> CloudItemRecord {
        let originalSize = try StreamingHasher.fileSize(at: request.exportedFileURL)
        onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.hashing"), fraction: 0.05))
        let originalSHA256 = try StreamingHasher.sha256Hex(ofFileAt: request.exportedFileURL)

        // Content-level deduplication: avoid re-uploading identical file bytes
        if let existing = try await database.fetchSyncedItem(bySHA256: originalSHA256) {
            if existing.photoLocalId != request.photoLocalId {
                try await database.attachPhotoLocalId(request.photoLocalId, toItemUUID: existing.itemUUID)
            }
            return existing
        }

        let encryptionEnabled = await encryptionService.isEncryptionEnabled
        let maxTelegramSize = await telegramClient.effectiveMaxUploadFileSizeBytes()
        let safeSinglePartCeiling = max(64 * 1024 * 1024, maxTelegramSize - Self.telegramSafetyHeadroomBytes)

        // Decide whether to archive & split into volumes:
        // Videos > 1 GiB OR any file exceeding the active account's safe single-file Telegram limit
        let shouldArchiveAndSplit = (request.mediaKind == .video && originalSize > Self.defaultVideoSplitThresholdBytes)
            || originalSize > safeSinglePartCeiling

        let workDir = try directoryManager.makeTempSubdirectory(accountKey: accountKey, prefix: "upload-\(request.itemUUID.prefix(8))")
        defer {
            SecureFileDeleter.delete(at: workDir)
        }

        if shouldArchiveAndSplit {
            return try await uploadMultiVolumeArchivedItem(
                request: request,
                originalSize: originalSize,
                originalSHA256: originalSHA256,
                binding: binding,
                workDir: workDir,
                safePartLimit: min(Self.defaultVideoSplitThresholdBytes, safeSinglePartCeiling),
                encryptionEnabled: encryptionEnabled,
                database: database,
                onStage: onStage
            )
        } else {
            do {
                return try await uploadSingleDocumentItem(
                    request: request,
                    originalSize: originalSize,
                    originalSHA256: originalSHA256,
                    binding: binding,
                    workDir: workDir,
                    encryptionEnabled: encryptionEnabled,
                    database: database,
                    onStage: onStage
                )
            } catch TGDriveError.fileTooLargeForTelegram(_, let maxAllowed) {
                // Dynamically split into smaller parts if Telegram enforces a lower limit at runtime
                let adaptiveLimit = max(64 * 1024 * 1024, min(Self.defaultVideoSplitThresholdBytes, maxAllowed - Self.telegramSafetyHeadroomBytes))
                return try await uploadMultiVolumeArchivedItem(
                    request: request,
                    originalSize: originalSize,
                    originalSHA256: originalSHA256,
                    binding: binding,
                    workDir: workDir,
                    safePartLimit: adaptiveLimit,
                    encryptionEnabled: encryptionEnabled,
                    database: database,
                    onStage: onStage
                )
            }
        }
    }

    // MARK: - Single Lossless Document Pipeline (Photos & Standard Videos)

    private func uploadSingleDocumentItem(
        request: UploadAssetRequest,
        originalSize: Int64,
        originalSHA256: String,
        binding: CloudBinding,
        workDir: URL,
        encryptionEnabled: Bool,
        database: SQLiteMetadataDatabase,
        onStage: (@Sendable (UploadStageUpdate) -> Void)?
    ) async throws -> CloudItemRecord {
        // Reserve disk space for copy/encryption
        try directoryManager.ensureDiskSpace(requiredBytes: encryptionEnabled ? (originalSize + 64 * 1024 * 1024) : 64 * 1024 * 1024)

        let uploadFilename: String
        let uploadFileURL: URL
        let uploadedSHA256: String
        let uploadedSize: Int64
        let encryptionMeta: EncryptionMetadata?

        if encryptionEnabled {
            onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.encrypting"), fraction: 0.15))
            uploadFilename = "\(request.itemUUID).tgenc"
            uploadFileURL = workDir.appendingPathComponent(uploadFilename, isDirectory: false)
            guard let encResult = try await encryptionService.encryptFileIfEnabled(
                inputURL: request.exportedFileURL,
                outputURL: uploadFileURL,
                progress: { done, total in
                    let frac = total > 0 ? 0.15 + 0.25 * (Double(done) / Double(total)) : 0.25
                    onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.encrypting"), fraction: frac))
                }
            ) else {
                throw TGDriveError.encryptionPasswordRequired
            }
            encryptionMeta = encResult.metadata
            uploadedSHA256 = encResult.encryptedSHA256
            uploadedSize = encResult.encryptedSize
        } else {
            // Preserve exact original filename when unencrypted so Telegram stores exact original file
            let safeName = (try? ZIP64StreamArchiver.sanitizeEntryFilename(request.originalFilename)) ?? "\(request.itemUUID).bin"
            uploadFilename = safeName
            uploadFileURL = workDir.appendingPathComponent(safeName, isDirectory: false)
            try FileManager.default.copyItem(at: request.exportedFileURL, to: uploadFileURL)
            encryptionMeta = nil
            uploadedSHA256 = originalSHA256
            uploadedSize = originalSize
        }

        // Persist in-progress record BEFORE upload
        let initialRecord = CloudItemRecord(
            itemUUID: request.itemUUID,
            photoLocalId: request.photoLocalId,
            mediaKind: request.mediaKind,
            originalFilename: request.originalFilename,
            originalUTType: request.originalUTType,
            originalSize: originalSize,
            originalSHA256: originalSHA256,
            createdAt: request.creationDate,
            uploadedAt: Date(),
            pixelWidth: request.pixelWidth,
            pixelHeight: request.pixelHeight,
            durationSeconds: request.durationSeconds,
            isArchived: false,
            isEncrypted: encryptionEnabled,
            encryption: encryptionMeta,
            manifestMessageId: nil,
            manifestRemoteUniqueId: nil,
            status: .uploading,
            errorMessage: nil,
            localDeletedAt: nil,
            partCount: 1,
            totalUploadedBytes: 0,
            parts: []
        )
        try await database.upsertItem(initialRecord)

        // Upload document to Telegram and wait for server confirmation
        onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.uploading_doc"), fraction: 0.45))
        let captionSummary = "TGDrive · \(request.originalFilename) · \(ByteFormatting.string(from: originalSize))\(encryptionEnabled ? " · 🔒 AES-256" : "")"
        let confirmation = try await sendDocumentWithRetry(
            chatId: binding.chatId,
            localFileURL: uploadFileURL,
            caption: captionSummary,
            progress: { sent, total in
                let ratio = total > 0 ? Double(sent) / Double(total) : 0
                onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.uploading"), fraction: 0.45 + 0.40 * ratio))
            }
        )

        // Clean up temporary upload copy immediately
        SecureFileDeleter.delete(at: uploadFileURL)

        let confirmedPart = CloudPartRecord(
            itemUUID: request.itemUUID,
            partIndex: 1,
            filename: uploadFilename,
            plaintextSize: originalSize,
            uploadedSize: uploadedSize,
            plaintextSHA256: originalSHA256,
            uploadedSHA256: uploadedSHA256,
            telegramMessageId: confirmation.messageId,
            telegramFileId: confirmation.fileId,
            telegramRemoteUniqueId: confirmation.remoteUniqueId,
            isConfirmed: true
        )

        // Build & upload self-contained manifest JSON document for reinstall recovery
        onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.manifest"), fraction: 0.90))
        let manifest = TGDriveManifest(
            cloudUUID: binding.cloudUUID,
            itemUUID: request.itemUUID,
            photoLocalId: request.photoLocalId,
            mediaKind: request.mediaKind,
            originalFilename: request.originalFilename,
            originalUTType: request.originalUTType,
            originalSize: originalSize,
            originalSHA256: originalSHA256,
            creationDate: request.creationDate,
            uploadedAt: Date(),
            pixelWidth: request.pixelWidth,
            pixelHeight: request.pixelHeight,
            durationSeconds: request.durationSeconds,
            isArchived: false,
            archiveFormat: nil,
            isEncrypted: encryptionEnabled,
            encryption: encryptionMeta,
            partCount: 1,
            parts: [
                TGDriveManifestPart(
                    index: 1,
                    filename: uploadFilename,
                    plaintextSize: originalSize,
                    uploadedSize: uploadedSize,
                    plaintextSHA256: originalSHA256,
                    uploadedSHA256: uploadedSHA256,
                    telegramMessageId: confirmation.messageId,
                    telegramRemoteUniqueId: confirmation.remoteUniqueId
                )
            ]
        )

        let manifestConfirmation = try await uploadManifestDocument(
            manifest: manifest,
            chatId: binding.chatId,
            workDir: workDir
        )

        let finalized = CloudItemRecord(
            itemUUID: request.itemUUID,
            photoLocalId: request.photoLocalId,
            mediaKind: request.mediaKind,
            originalFilename: request.originalFilename,
            originalUTType: request.originalUTType,
            originalSize: originalSize,
            originalSHA256: originalSHA256,
            createdAt: request.creationDate,
            uploadedAt: manifest.uploadedAt,
            pixelWidth: request.pixelWidth,
            pixelHeight: request.pixelHeight,
            durationSeconds: request.durationSeconds,
            isArchived: false,
            isEncrypted: encryptionEnabled,
            encryption: encryptionMeta,
            manifestMessageId: manifestConfirmation.messageId,
            manifestRemoteUniqueId: manifestConfirmation.remoteUniqueId,
            status: .synced,
            errorMessage: nil,
            localDeletedAt: nil,
            partCount: 1,
            totalUploadedBytes: uploadedSize,
            parts: [confirmedPart]
        )
        try await database.upsertItem(finalized)
        onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.synced"), fraction: 1.0))
        return finalized
    }

    // MARK: - Huge Video Streaming ZIP64 + Multi-Volume Pipeline

    private func uploadMultiVolumeArchivedItem(
        request: UploadAssetRequest,
        originalSize: Int64,
        originalSHA256: String,
        binding: CloudBinding,
        workDir: URL,
        safePartLimit: Int64,
        encryptionEnabled: Bool,
        database: SQLiteMetadataDatabase,
        onStage: (@Sendable (UploadStageUpdate) -> Void)?
    ) async throws -> CloudItemRecord {
        // Reserve disk space for ZIP volumes (+1 part buffer if encrypting)
        let extraForEncrypt = encryptionEnabled ? safePartLimit : 0
        try directoryManager.ensureDiskSpace(requiredBytes: originalSize + extraForEncrypt + 128 * 1024 * 1024)

        let volumesDir = workDir.appendingPathComponent("volumes", isDirectory: true)
        onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.archiving_split"), fraction: 0.10))

        let splitResult = try ZIP64StreamArchiver.archiveAndSplit(
            sourceFileURL: request.exportedFileURL,
            entryFilename: request.originalFilename,
            itemUUID: request.itemUUID,
            outputDirectory: volumesDir,
            volumeSizeBytes: safePartLimit,
            progress: { done, total in
                let ratio = total > 0 ? Double(done) / Double(total) : 0
                onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.archiving"), fraction: 0.10 + 0.25 * ratio))
            }
        )

        let partCount = splitResult.parts.count
        var confirmedParts: [CloudPartRecord] = []
        var manifestParts: [TGDriveManifestPart] = []
        var totalUploadedBytes: Int64 = 0
        var lastEncryptionMeta: EncryptionMetadata?

        let draftItem = CloudItemRecord(
            itemUUID: request.itemUUID,
            photoLocalId: request.photoLocalId,
            mediaKind: request.mediaKind,
            originalFilename: request.originalFilename,
            originalUTType: request.originalUTType,
            originalSize: originalSize,
            originalSHA256: originalSHA256,
            createdAt: request.creationDate,
            uploadedAt: Date(),
            pixelWidth: request.pixelWidth,
            pixelHeight: request.pixelHeight,
            durationSeconds: request.durationSeconds,
            isArchived: true,
            isEncrypted: encryptionEnabled,
            encryption: nil,
            manifestMessageId: nil,
            manifestRemoteUniqueId: nil,
            status: .uploading,
            errorMessage: nil,
            localDeletedAt: nil,
            partCount: partCount,
            totalUploadedBytes: 0,
            parts: []
        )
        try await database.upsertItem(draftItem)

        for part in splitResult.parts {
            try Task.checkCancellation()
            let baseProgress = 0.35 + 0.55 * (Double(part.partIndex - 1) / Double(max(1, partCount)))
            let partSpan = 0.55 / Double(max(1, partCount))

            let uploadURL: URL
            let uploadFilename: String
            let uploadedSize: Int64
            let uploadedSHA256: String

            if encryptionEnabled {
                onStage?(UploadStageUpdate(
                    stage: TGL10n.tr("upload.stage.encrypting_part", Int64(part.partIndex), Int64(partCount)),
                    fraction: baseProgress
                ))
                uploadFilename = "\(part.filename).tgenc"
                uploadURL = workDir.appendingPathComponent(uploadFilename, isDirectory: false)
                guard let encResult = try await encryptionService.encryptFileIfEnabled(
                    inputURL: part.fileURL,
                    outputURL: uploadURL,
                    progress: { done, total in
                        let frac = total > 0 ? Double(done) / Double(total) : 0
                        onStage?(UploadStageUpdate(
                            stage: TGL10n.tr("upload.stage.encrypting_part", Int64(part.partIndex), Int64(partCount)),
                            fraction: baseProgress + partSpan * 0.3 * frac
                        ))
                    }
                ) else {
                    throw TGDriveError.encryptionPasswordRequired
                }
                lastEncryptionMeta = encResult.metadata
                uploadedSize = encResult.encryptedSize
                uploadedSHA256 = encResult.encryptedSHA256
                // Free plaintext volume immediately after encrypting it
                SecureFileDeleter.delete(at: part.fileURL)
            } else {
                uploadURL = part.fileURL
                uploadFilename = part.filename
                uploadedSize = part.sizeBytes
                uploadedSHA256 = part.sha256
            }

            onStage?(UploadStageUpdate(
                stage: TGL10n.tr("upload.stage.uploading_part", Int64(part.partIndex), Int64(partCount)),
                fraction: baseProgress + partSpan * 0.3
            ))

            let caption = "TGDrive Video Part \(part.partIndex)/\(partCount) · \(request.originalFilename) · ID \(request.itemUUID.prefix(8))"
            let confirmation = try await sendDocumentWithRetry(
                chatId: binding.chatId,
                localFileURL: uploadURL,
                caption: caption,
                progress: { sent, total in
                    let frac = total > 0 ? Double(sent) / Double(total) : 0
                    onStage?(UploadStageUpdate(
                        stage: TGL10n.tr("upload.stage.uploading_part", Int64(part.partIndex), Int64(partCount)),
                        fraction: baseProgress + partSpan * (0.3 + 0.7 * frac)
                    ))
                }
            )

            // Free temporary volume immediately after Telegram confirms receipt
            SecureFileDeleter.delete(at: uploadURL)

            let partRecord = CloudPartRecord(
                itemUUID: request.itemUUID,
                partIndex: part.partIndex,
                filename: uploadFilename,
                plaintextSize: part.sizeBytes,
                uploadedSize: uploadedSize,
                plaintextSHA256: part.sha256,
                uploadedSHA256: uploadedSHA256,
                telegramMessageId: confirmation.messageId,
                telegramFileId: confirmation.fileId,
                telegramRemoteUniqueId: confirmation.remoteUniqueId,
                isConfirmed: true
            )
            try await database.upsertPart(partRecord)
            confirmedParts.append(partRecord)
            totalUploadedBytes += uploadedSize

            manifestParts.append(TGDriveManifestPart(
                index: part.partIndex,
                filename: uploadFilename,
                plaintextSize: part.sizeBytes,
                uploadedSize: uploadedSize,
                plaintextSHA256: part.sha256,
                uploadedSHA256: uploadedSHA256,
                telegramMessageId: confirmation.messageId,
                telegramRemoteUniqueId: confirmation.remoteUniqueId
            ))
        }

        // Upload verified manifest JSON document after ALL parts are confirmed
        onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.video_manifest"), fraction: 0.93))
        let manifest = TGDriveManifest(
            cloudUUID: binding.cloudUUID,
            itemUUID: request.itemUUID,
            photoLocalId: request.photoLocalId,
            mediaKind: request.mediaKind,
            originalFilename: request.originalFilename,
            originalUTType: request.originalUTType,
            originalSize: originalSize,
            originalSHA256: originalSHA256,
            creationDate: request.creationDate,
            uploadedAt: Date(),
            pixelWidth: request.pixelWidth,
            pixelHeight: request.pixelHeight,
            durationSeconds: request.durationSeconds,
            isArchived: true,
            archiveFormat: "zip64-store",
            isEncrypted: encryptionEnabled,
            encryption: lastEncryptionMeta,
            partCount: partCount,
            parts: manifestParts
        )

        let manifestConfirmation = try await uploadManifestDocument(
            manifest: manifest,
            chatId: binding.chatId,
            workDir: workDir
        )

        let finalized = CloudItemRecord(
            itemUUID: request.itemUUID,
            photoLocalId: request.photoLocalId,
            mediaKind: request.mediaKind,
            originalFilename: request.originalFilename,
            originalUTType: request.originalUTType,
            originalSize: originalSize,
            originalSHA256: originalSHA256,
            createdAt: request.creationDate,
            uploadedAt: manifest.uploadedAt,
            pixelWidth: request.pixelWidth,
            pixelHeight: request.pixelHeight,
            durationSeconds: request.durationSeconds,
            isArchived: true,
            isEncrypted: encryptionEnabled,
            encryption: lastEncryptionMeta,
            manifestMessageId: manifestConfirmation.messageId,
            manifestRemoteUniqueId: manifestConfirmation.remoteUniqueId,
            status: .synced,
            errorMessage: nil,
            localDeletedAt: nil,
            partCount: partCount,
            totalUploadedBytes: totalUploadedBytes,
            parts: confirmedParts
        )
        try await database.upsertItem(finalized)
        onStage?(UploadStageUpdate(stage: TGL10n.tr("upload.stage.video_synced"), fraction: 1.0))
        return finalized
    }

    // MARK: - Manifest & Retries

    private func uploadManifestDocument(
        manifest: TGDriveManifest,
        chatId: Int64,
        workDir: URL
    ) async throws -> TelegramUploadConfirmation {
        let jsonData = try TGDriveManifest.encodeJSON(manifest)
        let manifestURL = workDir.appendingPathComponent("\(manifest.itemUUID)\(TGDriveManifest.manifestFileSuffix)")
        try jsonData.write(to: manifestURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        defer { SecureFileDeleter.delete(at: manifestURL) }

        let caption = "TGDrive Manifest · \(manifest.originalFilename) · \(manifest.partCount) parts · SHA256:\(manifest.originalSHA256.prefix(12))"
        return try await sendDocumentWithRetry(
            chatId: chatId,
            localFileURL: manifestURL,
            caption: caption,
            progress: nil
        )
    }

    private func sendDocumentWithRetry(
        chatId: Int64,
        localFileURL: URL,
        caption: String,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> TelegramUploadConfirmation {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await telegramClient.sendDocument(
                    chatId: chatId,
                    localFileURL: localFileURL,
                    caption: caption,
                    progress: progress
                )
            } catch let tgErr as TGDriveError {
                switch tgErr {
                case .floodWait(let seconds):
                    attempt += 1
                    if attempt > maxRetriesPerPart { throw tgErr }
                    let waitSecs = UInt64(min(max(seconds, 1), 120))
                    TGLog.warning("UploadManager", "FloodWait \(waitSecs)s before retrying upload (attempt \(attempt)).")
                    try await Task.sleep(nanoseconds: waitSecs * 1_000_000_000)

                case .proxyRequiredButUnavailable, .cancelled, .fileTooLargeForTelegram, .encryptionPasswordRequired:
                    // Do NOT silently retry non-transient / fail-closed proxy errors
                    throw tgErr

                default:
                    attempt += 1
                    if attempt > maxRetriesPerPart { throw tgErr }
                    let delay = UInt64(min(30, 1 << attempt))
                    TGLog.warning("UploadManager", "Transient upload failure; retrying in \(delay)s (attempt \(attempt)).")
                    try await Task.sleep(nanoseconds: delay * 1_000_000_000)
                }
            } catch {
                attempt += 1
                if attempt > maxRetriesPerPart { throw error }
                let delay = UInt64(min(30, 1 << attempt))
                try await Task.sleep(nanoseconds: delay * 1_000_000_000)
            }
        }
    }
}
