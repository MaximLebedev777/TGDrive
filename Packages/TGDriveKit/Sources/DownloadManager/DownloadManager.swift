import ArchiveManager
import EncryptionManager
import Foundation
import StorageManager
import TelegramClient
import TGDriveModels

public struct RestoreProgressUpdate: Sendable {
    public let stage: String
    public let fraction: Double
}

/// Downloads cloud items (single photos/videos OR multi-part ZIP64 archives) from Telegram,
/// verifies every part's SHA-256, decrypts AES-256-GCM if encrypted, safely unpacks ZIP64 volumes
/// with path-traversal protection, and verifies the final restored original SHA-256.
public actor DownloadManager {
    private let telegramClient: any TelegramClientProtocol
    private let directoryManager: AccountDirectoryManager
    private let encryptionService: EncryptionService

    public init(
        telegramClient: any TelegramClientProtocol,
        directoryManager: AccountDirectoryManager,
        encryptionService: EncryptionService
    ) {
        self.telegramClient = telegramClient
        self.directoryManager = directoryManager
        self.encryptionService = encryptionService
    }

    /// Downloads, verifies, optionally decrypts & unpacks `item` into a clean file inside `workDir`.
    /// Caller is responsible for copying/saving into Photos and calling `SecureFileDeleter.delete(at: workDir)`.
    public func downloadAndRestoreOriginal(
        item: CloudItemRecord,
        binding: CloudBinding,
        accountKey: String,
        decryptionPassword: String? = nil,
        onProgress: (@Sendable (RestoreProgressUpdate) -> Void)? = nil
    ) async throws -> (restoredFileURL: URL, cleanupDirectory: URL) {
        let orderedParts = item.parts.sorted { $0.partIndex < $1.partIndex }
        guard !orderedParts.isEmpty, orderedParts.count == item.partCount else {
            throw TGDriveError.downloadFailed(TGL10n.tr("error.incomplete_parts", Int64(orderedParts.count), Int64(item.partCount)))
        }

        // Check device storage before downloading (need room for downloaded parts + restored original)
        let requiredBytes = item.originalSize + (item.isArchived ? item.totalUploadedBytes : 64 * 1024 * 1024)
        try directoryManager.ensureDiskSpace(requiredBytes: requiredBytes)

        let workDir = try directoryManager.makeTempSubdirectory(
            accountKey: accountKey,
            prefix: "restore-\(item.itemUUID.prefix(8))"
        )

        do {
            var plaintextPartURLs: [URL] = []
            let totalParts = orderedParts.count

            for (idx, part) in orderedParts.enumerated() {
                try Task.checkCancellation()
                let baseFrac = Double(idx) / Double(totalParts) * 0.70
                let span = 0.70 / Double(totalParts)

                onProgress?(RestoreProgressUpdate(
                    stage: TGL10n.tr("download.stage.downloading_part", Int64(part.partIndex), Int64(totalParts)),
                    fraction: baseFrac
                ))

                let tdLocalURL = try await telegramClient.downloadDocument(
                    chatId: binding.chatId,
                    messageId: part.telegramMessageId,
                    progress: { downloaded, total in
                        let ratio = total > 0 ? Double(downloaded) / Double(total) : 0
                        onProgress?(RestoreProgressUpdate(
                            stage: TGL10n.tr("download.stage.downloading_part", Int64(part.partIndex), Int64(totalParts)),
                            fraction: baseFrac + span * 0.75 * ratio
                        ))
                    }
                )

                // Step 1: Verify exact SHA-256 of the downloaded Telegram document BEFORE decrypting/unpacking!
                onProgress?(RestoreProgressUpdate(
                    stage: TGL10n.tr("download.stage.verifying_part", Int64(part.partIndex), Int64(totalParts)),
                    fraction: baseFrac + span * 0.78
                ))
                let downloadedSHA = try StreamingHasher.sha256Hex(ofFileAt: tdLocalURL)
                guard downloadedSHA.lowercased() == part.uploadedSHA256.lowercased() else {
                    throw TGDriveError.integrityCheckFailed(
                        expected: part.uploadedSHA256,
                        actual: downloadedSHA
                    )
                }

                // Step 2: Decrypt if encrypted
                if item.isEncrypted {
                    onProgress?(RestoreProgressUpdate(
                        stage: TGL10n.tr("download.stage.decrypting_aes_part", Int64(part.partIndex), Int64(totalParts)),
                        fraction: baseFrac + span * 0.82
                    ))
                    let decryptedName = String(format: "part_%03d.dec", part.partIndex)
                    let decryptedURL = workDir.appendingPathComponent(decryptedName, isDirectory: false)
                    let plainSHA = try await encryptionService.decryptFile(
                        inputURL: tdLocalURL,
                        outputURL: decryptedURL,
                        explicitPassword: decryptionPassword,
                        progress: { done, total in
                            let ratio = total > 0 ? Double(done) / Double(total) : 0
                            onProgress?(RestoreProgressUpdate(
                                stage: TGL10n.tr("download.stage.decrypting_part", Int64(part.partIndex), Int64(totalParts)),
                                fraction: baseFrac + span * (0.82 + 0.18 * ratio)
                            ))
                        }
                    )
                    guard plainSHA.lowercased() == part.plaintextSHA256.lowercased() else {
                        throw TGDriveError.integrityCheckFailed(
                            expected: part.plaintextSHA256,
                            actual: plainSHA
                        )
                    }
                    plaintextPartURLs.append(decryptedURL)
                } else {
                    let safePartName = String(format: "part_%03d.raw", part.partIndex)
                    let localCopy = workDir.appendingPathComponent(safePartName, isDirectory: false)
                    try FileManager.default.copyItem(at: tdLocalURL, to: localCopy)
                    plaintextPartURLs.append(localCopy)
                }

                // Reclaim TDLib's internal download cache immediately
                if part.telegramFileId > 0 {
                    await telegramClient.deleteLocalTDLibFileCache(fileId: part.telegramFileId)
                }
            }

            // Step 3: Reassemble & extract ZIP64 archive (if archived), or finalize single original file
            if item.isArchived {
                onProgress?(RestoreProgressUpdate(stage: TGL10n.tr("download.stage.extracting_zip"), fraction: 0.72))
                let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
                let (extractedURL, _, _) = try ZIP64StreamArchiver.extractFromVolumes(
                    volumeURLs: plaintextPartURLs,
                    destinationDirectory: extractDir,
                    expectedOriginalSHA256: item.originalSHA256,
                    progress: { done, total in
                        let ratio = total > 0 ? Double(done) / Double(total) : 0
                        onProgress?(RestoreProgressUpdate(
                            stage: TGL10n.tr("download.stage.extracting_verify"),
                            fraction: 0.72 + 0.25 * ratio
                        ))
                    }
                )
                // Clean up intermediate archive volumes right away
                for url in plaintextPartURLs {
                    SecureFileDeleter.delete(at: url)
                }
                onProgress?(RestoreProgressUpdate(stage: TGL10n.tr("download.stage.ready_to_save"), fraction: 0.98))
                return (extractedURL, workDir)
            } else {
                guard let singleURL = plaintextPartURLs.first else {
                    throw TGDriveError.downloadFailed(TGL10n.tr("error.restore_failed"))
                }
                onProgress?(RestoreProgressUpdate(stage: TGL10n.tr("download.stage.final_hash"), fraction: 0.85))
                let finalSHA = try StreamingHasher.sha256Hex(ofFileAt: singleURL)
                guard finalSHA.lowercased() == item.originalSHA256.lowercased() else {
                    throw TGDriveError.integrityCheckFailed(
                        expected: item.originalSHA256,
                        actual: finalSHA
                    )
                }
                let safeOriginalName = (try? ZIP64StreamArchiver.sanitizeEntryFilename(item.originalFilename))
                    ?? "\(item.itemUUID).bin"
                let finalURL = workDir.appendingPathComponent(safeOriginalName, isDirectory: false)
                if finalURL != singleURL {
                    if FileManager.default.fileExists(atPath: finalURL.path) {
                        try FileManager.default.removeItem(at: finalURL)
                    }
                    try FileManager.default.moveItem(at: singleURL, to: finalURL)
                }
                onProgress?(RestoreProgressUpdate(stage: TGL10n.tr("download.stage.ready_to_save"), fraction: 0.98))
                return (finalURL, workDir)
            }
        } catch {
            SecureFileDeleter.delete(at: workDir)
            throw error
        }
    }
}
