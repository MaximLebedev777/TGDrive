import CloudManager
import Combine
import EncryptionManager
import Foundation
import MetadataDatabase
import PhotoLibrary
import ProxyManager
import StorageManager
import TelegramClient
import TGDriveModels
import UploadManager

/// Orchestrates user-initiated media synchronization from PhotoKit into the TGDrive Telegram channel.
///
/// Key guarantees:
/// - Never starts automatically upon Photos permission grant; starts ONLY on explicit user action.
/// - Deduplicates via PhotoKit local identifier + streaming SHA-256.
/// - Controlled concurrency (photos up to `maxConcurrentPhotoUploads`, large videos serialized).
/// - Supports pause, resume, cancellation, persistent queue recovery, and opportunistic BGProcessingTask slices.
@MainActor
public final class SyncEngine: ObservableObject {
    @Published public private(set) var progress = SyncProgressSnapshot()
    @Published public var maxConcurrentPhotoUploads: Int = 2

    private let photoLibrary: PhotoLibraryService
    private let uploadManager: UploadManager
    private let cloudManager: CloudManager
    private let encryptionService: EncryptionService
    private let proxyManager: ProxyManager
    private let directoryManager: AccountDirectoryManager

    private var database: SQLiteMetadataDatabase?
    private var accountKey: String = "default"
    private var syncTask: Task<Void, Never>?
    private var isPausedFlag: Bool = false

    public init(
        photoLibrary: PhotoLibraryService,
        uploadManager: UploadManager,
        cloudManager: CloudManager,
        encryptionService: EncryptionService,
        proxyManager: ProxyManager,
        directoryManager: AccountDirectoryManager
    ) {
        self.photoLibrary = photoLibrary
        self.uploadManager = uploadManager
        self.cloudManager = cloudManager
        self.encryptionService = encryptionService
        self.proxyManager = proxyManager
        self.directoryManager = directoryManager
    }

    public func configure(accountKey: String, database: SQLiteMetadataDatabase?) {
        stopAndReset()
        self.accountKey = accountKey
        self.database = database
    }

    public func stopAndReset() {
        syncTask?.cancel()
        syncTask = nil
        isPausedFlag = false
        progress = SyncProgressSnapshot()
    }

    /// Starts synchronization (explicitly triggered by user tapping "Синхронизировать").
    public func startSync() {
        guard syncTask == nil else {
            if isPausedFlag { resumeSync() }
            return
        }
        isPausedFlag = false
        syncTask = Task { [weak self] in
            guard let self else { return }
            await self.runSyncLoop(isBackgroundSlice: false)
            self.syncTask = nil
        }
    }

    public func pauseSync() {
        guard syncTask != nil else { return }
        isPausedFlag = true
        progress = SyncProgressSnapshot(
            isRunning: true,
            isPaused: true,
            totalItems: progress.totalItems,
            completedItems: progress.completedItems,
            failedItems: progress.failedItems,
            skippedItems: progress.skippedItems,
            currentItemFilename: progress.currentItemFilename,
            currentItemStage: TGL10n.tr("sync.stage.paused"),
            currentItemFraction: progress.currentItemFraction,
            uploadedBytes: progress.uploadedBytes,
            totalBytes: progress.totalBytes,
            lastError: progress.lastError
        )
    }

    public func resumeSync() {
        guard isPausedFlag else { return }
        isPausedFlag = false
        progress = SyncProgressSnapshot(
            isRunning: true,
            isPaused: false,
            totalItems: progress.totalItems,
            completedItems: progress.completedItems,
            failedItems: progress.failedItems,
            skippedItems: progress.skippedItems,
            currentItemFilename: progress.currentItemFilename,
            currentItemStage: TGL10n.tr("sync.stage.resuming"),
            currentItemFraction: progress.currentItemFraction,
            uploadedBytes: progress.uploadedBytes,
            totalBytes: progress.totalBytes,
            lastError: nil
        )
    }

    public func cancelSync() {
        isPausedFlag = false
        syncTask?.cancel()
        syncTask = nil
        progress = SyncProgressSnapshot(
            isRunning: false,
            isPaused: false,
            totalItems: progress.totalItems,
            completedItems: progress.completedItems,
            failedItems: progress.failedItems,
            skippedItems: progress.skippedItems,
            currentItemFilename: nil,
            currentItemStage: TGL10n.tr("sync.stage.stopped"),
            currentItemFraction: 0,
            uploadedBytes: progress.uploadedBytes,
            totalBytes: progress.totalBytes,
            lastError: nil
        )
    }

    /// Opportunistic continuation slice invoked by iOS `BGProcessingTask` when pending items remain.
    public func runBackgroundSyncSlice() async {
        guard syncTask == nil, let database else { return }
        let pending = (try? await database.fetchPendingSyncQueue()) ?? []
        guard !pending.isEmpty else { return }
        await runSyncLoop(isBackgroundSlice: true)
    }

    // MARK: - Core Sync Pipeline

    private func runSyncLoop(isBackgroundSlice: Bool) async {
        guard let database, let binding = cloudManager.activeBinding else {
            progress = SyncProgressSnapshot(lastError: TGDriveError.cloudNotConnected.localizedDescription)
            return
        }

        // Fail-closed proxy verification BEFORE starting sync
        do {
            _ = try await proxyManager.ensureTransportReady()
        } catch {
            progress = SyncProgressSnapshot(lastError: error.localizedDescription)
            return
        }

        // If encryption is enabled, verify password session is unlocked
        if await encryptionService.isEncryptionEnabled {
            let unlocked = await encryptionService.isUnlockedForSession
            if !unlocked {
                progress = SyncProgressSnapshot(lastError: TGDriveError.encryptionPasswordRequired.localizedDescription)
                return
            }
        }

        progress = SyncProgressSnapshot(
            isRunning: true,
            isPaused: false,
            currentItemStage: TGL10n.tr("sync.stage.scanning")
        )

        let allAssets: [PhotoAssetDescriptor]
        do {
            allAssets = try await photoLibrary.fetchAllAssets()
        } catch {
            progress = SyncProgressSnapshot(isRunning: false, lastError: error.localizedDescription)
            return
        }

        // Filter out already verified synced assets by PhotoKit localIdentifier
        var pendingAssets: [PhotoAssetDescriptor] = []
        var skipped = 0
        for asset in allAssets {
            if let existing = try? await database.fetchSyncedItem(byPhotoLocalId: asset.localIdentifier),
               existing.isFullyVerifiedSynced {
                skipped += 1
            } else {
                pendingAssets.append(asset)
                try? await database.enqueueSyncItem(
                    photoLocalId: asset.localIdentifier,
                    itemUUID: UUID().uuidString.lowercased(),
                    mediaKind: asset.mediaKind
                )
            }
        }

        let totalBytes = pendingAssets.reduce(Int64(0)) { $0 + $1.estimatedSizeBytes }
        let totalCount = allAssets.count

        if pendingAssets.isEmpty {
            progress = SyncProgressSnapshot(
                isRunning: false,
                totalItems: totalCount,
                completedItems: 0,
                failedItems: 0,
                skippedItems: skipped,
                currentItemStage: TGL10n.tr("sync.stage.all_synced"),
                currentItemFraction: 1.0,
                uploadedBytes: 0,
                totalBytes: 0
            )
            await cloudManager.refreshStats()
            return
        }

        progress = SyncProgressSnapshot(
            isRunning: true,
            totalItems: totalCount,
            completedItems: 0,
            failedItems: 0,
            skippedItems: skipped,
            currentItemStage: TGL10n.tr("sync.stage.preparing", Int64(pendingAssets.count)),
            totalBytes: totalBytes
        )

        // Separate photos (controlled concurrent batching) and videos (serialized for RAM & disk safety)
        let photos = pendingAssets.filter { $0.mediaKind == .photo }
        let videos = pendingAssets.filter { $0.mediaKind == .video }

        var completedCount = 0
        var failedCount = 0
        var uploadedBytesSoFar: Int64 = 0
        var lastErr: String?

        // Phase 1: Controlled concurrent photo uploads
        let concurrency = isBackgroundSlice ? 1 : max(1, min(maxConcurrentPhotoUploads, 3))
        var photoCursor = 0

        while photoCursor < photos.count && !Task.isCancelled {
            await waitWhilePaused()
            if Task.isCancelled { break }

            let batchEnd = min(photoCursor + concurrency, photos.count)
            let batch = Array(photos[photoCursor..<batchEnd])
            photoCursor = batchEnd

            await withTaskGroup(of: (PhotoAssetDescriptor, Result<CloudItemRecord, Swift.Error>).self) { group in
                for descriptor in batch {
                    group.addTask { [weak self] in
                        guard let self else { return (descriptor, .failure(TGDriveError.cancelled)) }
                        let res = await self.processSingleAsset(
                            descriptor: descriptor,
                            binding: binding,
                            database: database
                        )
                        return (descriptor, res)
                    }
                }

                for await (descriptor, result) in group {
                    switch result {
                    case .success(let record):
                        completedCount += 1
                        uploadedBytesSoFar += record.originalSize
                        try? await database.removeSyncQueueEntry(photoLocalId: descriptor.localIdentifier)
                        await cloudManager.refreshStats()
                    case .failure(let error):
                        if (error as? TGDriveError) == .cancelled || error is CancellationError {
                            continue
                        }
                        failedCount += 1
                        lastErr = error.localizedDescription
                        try? await database.updateSyncQueueState(
                            photoLocalId: descriptor.localIdentifier,
                            state: .failed,
                            incrementAttempt: true,
                            error: error.localizedDescription
                        )
                    }

                    progress = SyncProgressSnapshot(
                        isRunning: true,
                        isPaused: isPausedFlag,
                        totalItems: totalCount,
                        completedItems: completedCount,
                        failedItems: failedCount,
                        skippedItems: skipped,
                        currentItemFilename: descriptor.originalFilename,
                        currentItemStage: TGL10n.tr("sync.stage.syncing_photos"),
                        currentItemFraction: 0,
                        uploadedBytes: uploadedBytesSoFar,
                        totalBytes: totalBytes,
                        lastError: lastErr
                    )
                }
            }
        }

        // Phase 2: Serialized video uploads (supports multi-GB streaming ZIP64 + split safely)
        for descriptor in videos {
            if Task.isCancelled { break }
            await waitWhilePaused()
            if Task.isCancelled { break }

            let result = await processSingleAsset(
                descriptor: descriptor,
                binding: binding,
                database: database
            )

            switch result {
            case .success(let record):
                completedCount += 1
                uploadedBytesSoFar += record.originalSize
                try? await database.removeSyncQueueEntry(photoLocalId: descriptor.localIdentifier)
                await cloudManager.refreshStats()
            case .failure(let error):
                if (error as? TGDriveError) == .cancelled || error is CancellationError {
                    break
                }
                failedCount += 1
                lastErr = error.localizedDescription
                try? await database.updateSyncQueueState(
                    photoLocalId: descriptor.localIdentifier,
                    state: .failed,
                    incrementAttempt: true,
                    error: error.localizedDescription
                )
            }

            progress = SyncProgressSnapshot(
                isRunning: true,
                isPaused: isPausedFlag,
                totalItems: totalCount,
                completedItems: completedCount,
                failedItems: failedCount,
                skippedItems: skipped,
                currentItemFilename: descriptor.originalFilename,
                currentItemStage: TGL10n.tr("sync.stage.syncing_videos"),
                currentItemFraction: 0,
                uploadedBytes: uploadedBytesSoFar,
                totalBytes: totalBytes,
                lastError: lastErr
            )
        }

        await cloudManager.refreshStats()

        let finishedStage: String
        if Task.isCancelled {
            finishedStage = TGL10n.tr("sync.stage.stopped")
        } else if failedCount > 0 {
            finishedStage = TGL10n.tr("sync.stage.done_with_errors", Int64(failedCount))
        } else {
            finishedStage = TGL10n.tr("sync.stage.done")
        }

        progress = SyncProgressSnapshot(
            isRunning: false,
            isPaused: false,
            totalItems: totalCount,
            completedItems: completedCount,
            failedItems: failedCount,
            skippedItems: skipped,
            currentItemFilename: nil,
            currentItemStage: finishedStage,
            currentItemFraction: failedCount == 0 ? 1.0 : progress.overallFraction,
            uploadedBytes: uploadedBytesSoFar,
            totalBytes: totalBytes,
            lastError: lastErr
        )
    }

    private func processSingleAsset(
        descriptor: PhotoAssetDescriptor,
        binding: CloudBinding,
        database: SQLiteMetadataDatabase
    ) async -> Result<CloudItemRecord, Swift.Error> {
        do {
            try Task.checkCancellation()
            _ = try await proxyManager.ensureTransportReady()

            try directoryManager.ensureDiskSpace(requiredBytes: descriptor.estimatedSizeBytes + 128 * 1024 * 1024)

            let ext = URL(fileURLWithPath: descriptor.originalFilename).pathExtension
            let tempExportURL = try directoryManager.makeTempFileURL(
                accountKey: accountKey,
                prefix: "export",
                ext: ext
            )
            defer { SecureFileDeleter.delete(at: tempExportURL) }

            updateActiveProgress(filename: descriptor.originalFilename, stage: TGL10n.tr("sync.stage.exporting_photos"), fraction: 0.02)

            let exported = try await photoLibrary.exportOriginalAsset(
                localIdentifier: descriptor.localIdentifier,
                to: tempExportURL,
                progress: { [weak self] frac in
                    guard let self else { return }
                    Task { @MainActor in
                        self.updateActiveProgress(
                            filename: descriptor.originalFilename,
                            stage: TGL10n.tr("sync.stage.exporting"),
                            fraction: 0.02 + 0.13 * frac
                        )
                    }
                }
            )

            let request = UploadAssetRequest(
                photoLocalId: descriptor.localIdentifier,
                mediaKind: descriptor.mediaKind,
                originalFilename: exported.filename,
                originalUTType: exported.uttype,
                creationDate: descriptor.creationDate,
                pixelWidth: descriptor.pixelWidth,
                pixelHeight: descriptor.pixelHeight,
                durationSeconds: descriptor.durationSeconds,
                exportedFileURL: tempExportURL
            )

            let record = try await uploadManager.uploadExportedAsset(
                request: request,
                binding: binding,
                accountKey: accountKey,
                database: database,
                onStage: { [weak self] update in
                    guard let self else { return }
                    Task { @MainActor in
                        self.updateActiveProgress(
                            filename: descriptor.originalFilename,
                            stage: update.stage,
                            fraction: 0.15 + 0.85 * update.fraction
                        )
                    }
                }
            )
            return .success(record)
        } catch {
            return .failure(error)
        }
    }

    private func updateActiveProgress(filename: String, stage: String, fraction: Double) {
        guard progress.isRunning else { return }
        progress = SyncProgressSnapshot(
            isRunning: progress.isRunning,
            isPaused: progress.isPaused,
            totalItems: progress.totalItems,
            completedItems: progress.completedItems,
            failedItems: progress.failedItems,
            skippedItems: progress.skippedItems,
            currentItemFilename: filename,
            currentItemStage: stage,
            currentItemFraction: fraction,
            uploadedBytes: progress.uploadedBytes,
            totalBytes: progress.totalBytes,
            lastError: progress.lastError
        )
    }

    private func waitWhilePaused() async {
        while isPausedFlag && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }
}
