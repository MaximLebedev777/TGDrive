import CloudDiscovery
import Combine
import Foundation
import MetadataDatabase
import StorageManager
import TelegramClient
import TGDriveModels

public enum CloudSetupState: Sendable, Equatable {
    case idle
    case discovering
    case creatingChannel
    case awaitingUserSelection([CloudChannelCandidate])
    case ready(CloudBinding, needsRebuild: Bool)
    case failed(String)
}

/// Manages creation, verification, persistence, and post-reinstall reconnection
/// of the user's private TGDrive Telegram cloud channel.
@MainActor
public final class CloudManager: ObservableObject {
    @Published public private(set) var setupState: CloudSetupState = .idle
    @Published public private(set) var activeBinding: CloudBinding?
    @Published public private(set) var stats: CloudStatsSummary = CloudStatsSummary()

    private let telegramClient: any TelegramClientProtocol
    private let discoveryService: CloudDiscoveryService
    private var database: SQLiteMetadataDatabase?

    public init(
        telegramClient: any TelegramClientProtocol,
        discoveryService: CloudDiscoveryService,
        database: SQLiteMetadataDatabase? = nil
    ) {
        self.telegramClient = telegramClient
        self.discoveryService = discoveryService
        self.database = database
    }

    public func attachDatabase(_ database: SQLiteMetadataDatabase?) {
        self.database = database
    }

    public func resetState() {
        activeBinding = nil
        stats = CloudStatsSummary()
        setupState = .idle
    }

    /// Runs right after Telegram authentication succeeds:
    /// 1. Validates any locally persisted binding.
    /// 2. If none (first launch or reinstall), discovers existing TGDrive channels in Telegram.
    /// 3. Connects automatically if 1 exists, asks user if multiple exist, or creates a new private channel if 0 exist.
    public func ensureCloudReady() async {
        guard let database else {
            setupState = .failed("Локальная база метаданных не инициализирована.")
            return
        }

        setupState = .discovering

        do {
            // Step 1: Check existing local binding first
            if let existing = try await database.fetchCloudBinding() {
                if try await discoveryService.verifyBinding(existing) {
                    self.activeBinding = existing
                    self.stats = try await database.fetchStatsSummary()
                    let isEmpty = (stats.syncedPhotosCount + stats.syncedVideosCount) == 0
                    self.setupState = .ready(existing, needsRebuild: isEmpty)
                    TGLog.info("CloudManager", "Verified existing TGDrive cloud binding.")
                    return
                } else {
                    TGLog.warning("CloudManager", "Previously linked cloud channel no longer valid; running discovery.")
                    try await database.clearCloudBinding()
                }
            }

            // Step 2: Discover across Telegram chats/channels (reinstall recovery!)
            let outcome = try await discoveryService.discoverClouds()
            switch outcome {
            case .foundSingle(let candidate):
                try await bindCandidate(candidate, triggerRebuildCheck: true)

            case .foundMultiple(let candidates):
                setupState = .awaitingUserSelection(candidates)

            case .notFound:
                try await createNewCloudChannel()
            }
        } catch {
            setupState = .failed(error.localizedDescription)
        }
    }

    /// Completes user selection when multiple TGDrive channels were found.
    public func selectCandidate(_ candidate: CloudChannelCandidate) async {
        do {
            try await bindCandidate(candidate, triggerRebuildCheck: true)
        } catch {
            setupState = .failed(error.localizedDescription)
        }
    }

    /// Creates a brand new private channel named "TGDrive" and publishes the canonical service marker + UUID.
    public func createNewCloudChannel() async throws {
        guard let database else {
            throw TGDriveError.databaseError("Database not attached")
        }
        setupState = .creatingChannel

        let marker = CloudServiceMarker()
        let description = "TGDrive Personal Cloud · ID: \(marker.tgdriveUUID)"
        let chat = try await telegramClient.createPrivateChannel(
            title: CloudDiscoveryService.defaultChannelTitle,
            description: description
        )
        guard let supergroupId = chat.supergroupId else {
            throw TGDriveError.cloudNotConnected
        }

        // Post canonical service marker message (`TGDrive service channel` + UUID JSON)
        let serviceMessage = try await telegramClient.sendTextMessage(
            chatId: chat.id,
            text: marker.formatMessageText()
        )

        let binding = CloudBinding(
            chatId: chat.id,
            supergroupId: supergroupId,
            cloudUUID: marker.tgdriveUUID,
            title: chat.title,
            serviceMessageId: serviceMessage.id,
            linkedAt: Date()
        )

        try await database.saveCloudBinding(binding)
        self.activeBinding = binding
        self.stats = try await database.fetchStatsSummary()
        self.setupState = .ready(binding, needsRebuild: false)
        TGLog.info("CloudManager", "Created new private TGDrive cloud channel with UUID \(marker.tgdriveUUID)")
    }

    public func refreshStats() async {
        guard let database else { return }
        if let updated = try? await database.fetchStatsSummary() {
            self.stats = updated
        }
    }

    private func bindCandidate(_ candidate: CloudChannelCandidate, triggerRebuildCheck: Bool) async throws {
        guard let database else {
            throw TGDriveError.databaseError("Database not attached")
        }
        let binding = CloudBinding(
            chatId: candidate.chatId,
            supergroupId: candidate.supergroupId,
            cloudUUID: candidate.cloudUUID,
            title: candidate.title,
            serviceMessageId: candidate.serviceMessageId,
            linkedAt: Date()
        )
        try await database.saveCloudBinding(binding)
        self.activeBinding = binding
        self.stats = try await database.fetchStatsSummary()
        let needsRebuild = triggerRebuildCheck && (stats.syncedPhotosCount + stats.syncedVideosCount) == 0
        self.setupState = .ready(binding, needsRebuild: needsRebuild)
        TGLog.info("CloudManager", "Reconnected to existing TGDrive cloud \(candidate.cloudUUID) (needsRebuild=\(needsRebuild))")
    }
}
