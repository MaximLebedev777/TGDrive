import CloudManager
import Combine
import DownloadManager
import EncryptionManager
import Foundation
import MetadataDatabase
import PhotoLibrary
import StorageManager
import TelegramClient
import TGDriveModels

/// Handles:
/// 1. Full local database reconstruction from Telegram channel manifests (after app reinstall).
/// 2. Downloading, verifying, decrypting, unpacking, and restoring original photos/videos into Photos.
/// 3. Safe "Free Up Space" verification and user-confirmed local deletion.
@MainActor
public final class RecoveryManager: ObservableObject {
    @Published public private(set) var cloudItems: [CloudItemRecord] = []
    @Published public private(set) var isRebuildingIndex: Bool = false
    @Published public private(set) var rebuildStatusMessage: String?
    @Published public private(set) var activeRestoreItemUUID: String?
    @Published public private(set) var restoreStage: String?
    @Published public private(set) var restoreFraction: Double = 0
    @Published public private(set) var lastError: String?

    @Published public private(set) var freeSpaceCandidates: [FreeSpaceCandidate] = []
    @Published public private(set) var isScanningFreeSpace: Bool = false
    @Published public private(set) var freeSpaceScanProgress: Double = 0

    private let telegramClient: any TelegramClientProtocol
    private let cloudManager: CloudManager
    private let downloadManager: DownloadManager
    private let photoLibrary: PhotoLibraryService
    private let directoryManager: AccountDirectoryManager

    private var database: SQLiteMetadataDatabase?
    private var accountKey: String = "default"

    public init(
        telegramClient: any TelegramClientProtocol,
        cloudManager: CloudManager,
        downloadManager: DownloadManager,
        photoLibrary: PhotoLibraryService,
        directoryManager: AccountDirectoryManager
    ) {
        self.telegramClient = telegramClient
        self.cloudManager = cloudManager
        self.downloadManager = downloadManager
        self.photoLibrary = photoLibrary
        self.directoryManager = directoryManager
    }

    public func configure(accountKey: String, database: SQLiteMetadataDatabase?) {
        self.accountKey = accountKey
        self.database = database
        self.cloudItems = []
        self.freeSpaceCandidates = []
        self.lastError = nil
    }

    public func loadCloudItems(filterKind: MediaKind? = nil, encryptedOnly: Bool = false) async {
        guard let database else {
            cloudItems = []
            return
        }
        do {
            cloudItems = try await database.fetchAllSyncedItems(filterKind: filterKind, encryptedOnly: encryptedOnly)
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Reinstall Recovery: Rebuild Local DB from Telegram Manifests

    /// Scans the connected TGDrive Telegram channel history, downloads & strictly validates every
    /// `*.tgdrive.manifest.json` file, and reconstructs the local SQLite database cleanly.
    public func rebuildDatabaseFromTelegramCloud() async {
        guard let database, let binding = cloudManager.activeBinding else {
            lastError = TGDriveError.cloudNotConnected.localizedDescription
            return
        }

        isRebuildingIndex = true
        lastError = nil
        rebuildStatusMessage = TGL10n.tr("recovery.scanning_channel")
        defer { isRebuildingIndex = false }

        do {
            var fromMessageId: Int64 = 0
            var manifestMessages: [(messageId: Int64, fileId: Int, remoteUniqueId: String)] = []
            var pages = 0

            while pages < 300 {
                try Task.checkCancellation()
                let messages = try await telegramClient.getChatHistory(
                    chatId: binding.chatId,
                    fromMessageId: fromMessageId,
                    limit: 100
                )
                if messages.isEmpty { break }

                for msg in messages {
                    if case .document(let doc) = msg.content,
                       doc.fileName.hasSuffix(TGDriveManifest.manifestFileSuffix) {
                        manifestMessages.append((msg.id, doc.file.fileId, doc.file.remoteUniqueId))
                    }
                }

                guard let oldest = messages.min(by: { $0.id < $1.id }),
                      oldest.id != fromMessageId else {
                    break
                }
                fromMessageId = oldest.id
                pages += 1
                rebuildStatusMessage = TGL10n.tr("recovery.found_manifests", Int64(manifestMessages.count))
            }

            var recoveredCount = 0
            for (idx, entry) in manifestMessages.enumerated() {
                try Task.checkCancellation()
                rebuildStatusMessage = TGL10n.tr("recovery.restoring_metadata", Int64(idx + 1), Int64(manifestMessages.count))

                do {
                    let localURL = try await telegramClient.downloadDocument(
                        chatId: binding.chatId,
                        messageId: entry.messageId,
                        progress: nil
                    )
                    let data = try Data(contentsOf: localURL)
                    let manifest = try TGDriveManifest.decodeJSON(data)

                    // Security: NEVER trust unverified or cross-cloud channel contents
                    guard manifest.validate(expectedCloudUUID: binding.cloudUUID) else {
                        TGLog.warning("Recovery", "Ignored invalid or foreign manifest in message \(entry.messageId).")
                        continue
                    }

                    let parts = manifest.parts.map { p in
                        CloudPartRecord(
                            itemUUID: manifest.itemUUID,
                            partIndex: p.index,
                            filename: p.filename,
                            plaintextSize: p.plaintextSize,
                            uploadedSize: p.uploadedSize,
                            plaintextSHA256: p.plaintextSHA256,
                            uploadedSHA256: p.uploadedSHA256,
                            telegramMessageId: p.telegramMessageId,
                            telegramFileId: 0,
                            telegramRemoteUniqueId: p.telegramRemoteUniqueId,
                            isConfirmed: true
                        )
                    }

                    let totalUploaded = parts.reduce(Int64(0)) { $0 + $1.uploadedSize }
                    let record = CloudItemRecord(
                        itemUUID: manifest.itemUUID,
                        photoLocalId: manifest.photoLocalId,
                        mediaKind: manifest.mediaKind,
                        originalFilename: manifest.originalFilename,
                        originalUTType: manifest.originalUTType,
                        originalSize: manifest.originalSize,
                        originalSHA256: manifest.originalSHA256,
                        createdAt: manifest.creationDate,
                        uploadedAt: manifest.uploadedAt,
                        pixelWidth: manifest.pixelWidth,
                        pixelHeight: manifest.pixelHeight,
                        durationSeconds: manifest.durationSeconds,
                        isArchived: manifest.isArchived,
                        isEncrypted: manifest.isEncrypted,
                        encryption: manifest.encryption,
                        manifestMessageId: entry.messageId,
                        manifestRemoteUniqueId: entry.remoteUniqueId,
                        status: .synced,
                        errorMessage: nil,
                        localDeletedAt: nil,
                        partCount: manifest.partCount,
                        totalUploadedBytes: totalUploaded,
                        parts: parts
                    )

                    try await database.upsertItem(record)
                    recoveredCount += 1
                    await telegramClient.deleteLocalTDLibFileCache(fileId: entry.fileId)
                } catch {
                    TGLog.warning("Recovery", "Skipped unreadable manifest message \(entry.messageId): \(error.localizedDescription)")
                }
            }

            rebuildStatusMessage = TGL10n.tr("recovery.recovered_items", Int64(recoveredCount))
            await loadCloudItems()
            await cloudManager.refreshStats()
        } catch {
            lastError = error.localizedDescription
            rebuildStatusMessage = nil
        }
    }

    // MARK: - Download, Decrypt, Extract & Save Original to Photos

    public func restoreItemToPhotos(
        _ item: CloudItemRecord,
        decryptionPassword: String? = nil
    ) async -> Bool {
        guard let binding = cloudManager.activeBinding else {
            lastError = TGDriveError.cloudNotConnected.localizedDescription
            return false
        }

        lastError = nil
        activeRestoreItemUUID = item.itemUUID
        restoreStage = TGL10n.tr("recovery.preparing_restore")
        restoreFraction = 0.02

        defer {
            activeRestoreItemUUID = nil
            restoreStage = nil
            restoreFraction = 0
        }

        do {
            let (restoredURL, cleanupDir) = try await downloadManager.downloadAndRestoreOriginal(
                item: item,
                binding: binding,
                accountKey: accountKey,
                decryptionPassword: decryptionPassword,
                onProgress: { [weak self] update in
                    guard let self else { return }
                    Task { @MainActor in
                        self.restoreStage = update.stage
                        self.restoreFraction = update.fraction
                    }
                }
            )
            defer { SecureFileDeleter.delete(at: cleanupDir) }

            restoreStage = TGL10n.tr("recovery.saving_to_photos")
            restoreFraction = 0.99

            let savedLocalId = try await photoLibrary.saveRestoredOriginal(
                fileURL: restoredURL,
                mediaKind: item.mediaKind,
                originalFilename: item.originalFilename,
                originalUTType: item.originalUTType
            )

            if let savedLocalId, let database {
                try? await database.attachPhotoLocalId(savedLocalId, toItemUUID: item.itemUUID)
                await loadCloudItems()
            }
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - Free Up Space ("Освободить место")

    /// Scans local Photos library + SQLite + live Telegram channel messages to identify ONLY
    /// 100% verified, completely uploaded, integrity-checked items safe to delete locally.
    public func scanFreeSpaceCandidates() async {
        guard let database, let binding = cloudManager.activeBinding else {
            lastError = TGDriveError.cloudNotConnected.localizedDescription
            return
        }

        isScanningFreeSpace = true
        freeSpaceScanProgress = 0
        lastError = nil
        freeSpaceCandidates = []
        defer { isScanningFreeSpace = false }

        do {
            let dbCandidates = try await database.fetchItemsEligibleForFreeSpace()
            let localIds = dbCandidates.compactMap(\.photoLocalId)
            let localAssetsMap = await photoLibrary.fetchExistingLocalAssets(localIdentifiers: localIds)

            let existingCandidates = dbCandidates.filter { item in
                guard let localId = item.photoLocalId else { return false }
                return localAssetsMap[localId] != nil && item.isFullyVerifiedSynced
            }

            guard !existingCandidates.isEmpty else {
                freeSpaceScanProgress = 1.0
                return
            }

            var verified: [FreeSpaceCandidate] = []
            let total = existingCandidates.count

            for (index, item) in existingCandidates.enumerated() {
                try Task.checkCancellation()
                guard let localId = item.photoLocalId else { continue }

                // Strict Online Cloud Verification: confirm EVERY part + manifest exists in Telegram
                // and matches the recorded remoteUniqueId!
                let isAvailableInCloud = await verifyAllPartsExistInTelegram(item: item, chatId: binding.chatId)
                if isAvailableInCloud {
                    let localSize = localAssetsMap[localId]?.estimatedSizeBytes ?? item.originalSize
                    verified.append(FreeSpaceCandidate(
                        item: item,
                        photoLocalIdentifier: localId,
                        estimatedReclaimableBytes: max(localSize, item.originalSize),
                        verifiedInTelegram: true
                    ))
                }
                freeSpaceScanProgress = Double(index + 1) / Double(total)
            }

            freeSpaceCandidates = verified
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Permanently deletes ONLY the user-selected verified local copies from iOS Photos.
    /// NEVER deletes anything from Telegram.
    public func deleteVerifiedLocalCopies(candidates: [FreeSpaceCandidate]) async -> Int {
        guard let database else { return 0 }
        let safeCandidates = candidates.filter { $0.verifiedInTelegram && $0.item.isFullyVerifiedSynced }
        guard !safeCandidates.isEmpty else { return 0 }

        lastError = nil
        let localIds = safeCandidates.map(\.photoLocalIdentifier)
        do {
            try await photoLibrary.deleteLocalAssets(localIdentifiers: localIds)
            try await database.markLocalDeleted(itemUUIDs: safeCandidates.map { $0.item.itemUUID })

            let removedSet = Set(safeCandidates.map(\.id))
            freeSpaceCandidates.removeAll { removedSet.contains($0.id) }
            photoLibrary.refreshLocalCounts()
            await loadCloudItems()
            return safeCandidates.count
        } catch {
            // If user taps "Don't Allow" on iOS system delete prompt, nothing is marked deleted.
            lastError = error.localizedDescription
            return 0
        }
    }

    private func verifyAllPartsExistInTelegram(item: CloudItemRecord, chatId: Int64) async -> Bool {
        guard item.isFullyVerifiedSynced,
              let manifestMessageId = item.manifestMessageId else {
            return false
        }

        // Verify manifest message exists in channel
        guard let manifestMsg = try? await telegramClient.getMessage(chatId: chatId, messageId: manifestMessageId),
              case .document(let manifestDoc) = manifestMsg.content,
              !manifestDoc.file.remoteUniqueId.isEmpty else {
            return false
        }
        if let expectedManifestUID = item.manifestRemoteUniqueId,
           !expectedManifestUID.isEmpty,
           manifestDoc.file.remoteUniqueId != expectedManifestUID {
            return false
        }

        // Verify EVERY part exists in channel with matching remoteUniqueId
        for part in item.parts {
            guard part.isConfirmed,
                  let msg = try? await telegramClient.getMessage(chatId: chatId, messageId: part.telegramMessageId),
                  case .document(let doc) = msg.content,
                  doc.file.remoteUniqueId == part.telegramRemoteUniqueId else {
                return false
            }
        }
        return true
    }
}
