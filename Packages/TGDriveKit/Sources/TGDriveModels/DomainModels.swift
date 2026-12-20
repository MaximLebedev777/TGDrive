import Foundation

// MARK: - Account & Auth Models

public struct TelegramAPICredentials: Sendable, Equatable {
    public let apiId: Int
    public let apiHash: String

    public init(apiId: Int, apiHash: String) {
        self.apiId = apiId
        self.apiHash = apiHash
    }
}

public struct TelegramAccountProfile: Sendable, Equatable, Codable, Identifiable {
    public let id: Int64
    public let firstName: String
    public let lastName: String
    public let username: String?
    public let phoneNumber: String
    public let isPremium: Bool

    public init(
        id: Int64,
        firstName: String,
        lastName: String,
        username: String?,
        phoneNumber: String,
        isPremium: Bool
    ) {
        self.id = id
        self.firstName = firstName
        self.lastName = lastName
        self.username = username
        self.phoneNumber = phoneNumber
        self.isPremium = isPremium
    }

    public var displayName: String {
        let combined = [firstName, lastName]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !combined.isEmpty { return combined }
        if let username, !username.isEmpty { return "@\(username)" }
        return "ID \(id)"
    }
}

public enum TelegramConnectionStatus: Sendable, Equatable {
    case disconnected
    case waitingForNetwork
    case connectingToProxy
    case connecting
    case updating
    case ready
    case proxyError(String)

    public var localizedTitle: String {
        switch self {
        case .disconnected: return TGL10n.tr("connection.disconnected")
        case .waitingForNetwork: return TGL10n.tr("connection.waiting_for_network")
        case .connectingToProxy: return TGL10n.tr("connection.connecting_to_proxy")
        case .connecting: return TGL10n.tr("connection.connecting")
        case .updating: return TGL10n.tr("connection.updating")
        case .ready: return TGL10n.tr("connection.ready")
        case .proxyError(let msg): return TGL10n.tr("connection.proxy_error", msg)
        }
    }

    public var isConnected: Bool {
        if case .ready = self { return true }
        return false
    }
}

public enum TelegramAuthStep: Sendable, Equatable {
    case apiCredentials
    case initializing
    case waitPhoneNumber
    case waitCode(phoneNumber: String, timeout: Int)
    case waitPassword(hint: String)
    case ready
    case loggingOut
    case closed
}

// MARK: - Cloud Channel & Service Marker Models

public struct CloudServiceMarker: Sendable, Codable, Equatable {
    public static let magicHeader = "TGDrive service channel"
    public static let currentSchema = "tgdrive.cloud.v1"

    public let schema: String
    public let tgdriveUUID: String
    public let createdAt: Date
    public let app: String
    public let version: String

    public init(
        schema: String = CloudServiceMarker.currentSchema,
        tgdriveUUID: String = UUID().uuidString.lowercased(),
        createdAt: Date = Date(),
        app: String = "TGDrive",
        version: String = "1.0"
    ) {
        self.schema = schema
        self.tgdriveUUID = tgdriveUUID
        self.createdAt = createdAt
        self.app = app
        self.version = version
    }

    enum CodingKeys: String, CodingKey {
        case schema
        case tgdriveUUID = "tgdrive_uuid"
        case createdAt = "created_at"
        case app
        case version
    }

    /// Formats the canonical first message posted in a TGDrive cloud channel.
    public func formatMessageText() -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let json = String(data: data, encoding: .utf8) else {
            return "\(Self.magicHeader)\n{\"schema\":\"\(schema)\",\"tgdrive_uuid\":\"\(tgdriveUUID)\"}"
        }
        return "\(Self.magicHeader)\n\(json)"
    }

    /// Parses a Telegram message text to verify whether it is a valid TGDrive service marker.
    public static func parse(from messageText: String) -> CloudServiceMarker? {
        let normalized = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.hasPrefix(magicHeader) else { return nil }
        let lines = normalized.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let firstLine = lines.first, firstLine == magicHeader else { return nil }

        // Check for JSON metadata on subsequent lines
        if lines.count >= 2 {
            let jsonPayload = lines.dropFirst().joined(separator: "\n")
            if let data = jsonPayload.data(using: .utf8) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let parsed = try? decoder.decode(CloudServiceMarker.self, from: data),
                   UUID(uuidString: parsed.tgdriveUUID) != nil {
                    return parsed
                }
            }
        }
        return nil
    }
}

public struct CloudChannelCandidate: Sendable, Equatable, Codable, Identifiable {
    public var id: Int64 { chatId }
    public let chatId: Int64
    public let supergroupId: Int64
    public let title: String
    public let cloudUUID: String
    public let serviceMessageId: Int64
    public let createdAt: Date
    public let isPrivate: Bool

    public init(
        chatId: Int64,
        supergroupId: Int64,
        title: String,
        cloudUUID: String,
        serviceMessageId: Int64,
        createdAt: Date,
        isPrivate: Bool
    ) {
        self.chatId = chatId
        self.supergroupId = supergroupId
        self.title = title
        self.cloudUUID = cloudUUID
        self.serviceMessageId = serviceMessageId
        self.createdAt = createdAt
        self.isPrivate = isPrivate
    }
}

public struct CloudBinding: Sendable, Equatable, Codable {
    public let chatId: Int64
    public let supergroupId: Int64
    public let cloudUUID: String
    public let title: String
    public let serviceMessageId: Int64
    public let linkedAt: Date

    public init(
        chatId: Int64,
        supergroupId: Int64,
        cloudUUID: String,
        title: String,
        serviceMessageId: Int64,
        linkedAt: Date = Date()
    ) {
        self.chatId = chatId
        self.supergroupId = supergroupId
        self.cloudUUID = cloudUUID
        self.title = title
        self.serviceMessageId = serviceMessageId
        self.linkedAt = linkedAt
    }
}

// MARK: - Media, Encryption & Manifest Models

public enum MediaKind: String, Sendable, Codable, CaseIterable {
    case photo
    case video

    public var localizedTitle: String {
        switch self {
        case .photo: return TGL10n.tr("media.photo")
        case .video: return TGL10n.tr("media.video")
        }
    }
}

public enum SyncItemStatus: String, Sendable, Codable {
    case pending
    case exporting
    case archiving
    case encrypting
    case uploading
    case verifying
    case synced
    case failed
    case paused
}

public struct EncryptionMetadata: Sendable, Codable, Equatable {
    public static let currentAlgorithm = "AES-256-GCM-CHUNKED-V1"
    public static let currentKDF = "Argon2id"

    public let algorithm: String
    public let kdf: String
    public let argon2TimeCost: UInt32
    public let argon2MemoryKiB: UInt32
    public let argon2Parallelism: UInt32
    public let chunkSize: UInt32
    public let saltBase64: String
    public let noncePrefixBase64: String
    public let plaintextSize: Int64

    public init(
        algorithm: String = EncryptionMetadata.currentAlgorithm,
        kdf: String = EncryptionMetadata.currentKDF,
        argon2TimeCost: UInt32,
        argon2MemoryKiB: UInt32,
        argon2Parallelism: UInt32,
        chunkSize: UInt32,
        saltBase64: String,
        noncePrefixBase64: String,
        plaintextSize: Int64
    ) {
        self.algorithm = algorithm
        self.kdf = kdf
        self.argon2TimeCost = argon2TimeCost
        self.argon2MemoryKiB = argon2MemoryKiB
        self.argon2Parallelism = argon2Parallelism
        self.chunkSize = chunkSize
        self.saltBase64 = saltBase64
        self.noncePrefixBase64 = noncePrefixBase64
        self.plaintextSize = plaintextSize
    }
}

public struct CloudPartRecord: Sendable, Codable, Equatable, Identifiable {
    public var id: String { "\(itemUUID)#\(partIndex)" }
    public let itemUUID: String
    public let partIndex: Int
    public let filename: String
    public let plaintextSize: Int64
    public let uploadedSize: Int64
    public let plaintextSHA256: String
    public let uploadedSHA256: String
    public let telegramMessageId: Int64
    public let telegramFileId: Int
    public let telegramRemoteUniqueId: String
    public let isConfirmed: Bool

    public init(
        itemUUID: String,
        partIndex: Int,
        filename: String,
        plaintextSize: Int64,
        uploadedSize: Int64,
        plaintextSHA256: String,
        uploadedSHA256: String,
        telegramMessageId: Int64,
        telegramFileId: Int,
        telegramRemoteUniqueId: String,
        isConfirmed: Bool
    ) {
        self.itemUUID = itemUUID
        self.partIndex = partIndex
        self.filename = filename
        self.plaintextSize = plaintextSize
        self.uploadedSize = uploadedSize
        self.plaintextSHA256 = plaintextSHA256
        self.uploadedSHA256 = uploadedSHA256
        self.telegramMessageId = telegramMessageId
        self.telegramFileId = telegramFileId
        self.telegramRemoteUniqueId = telegramRemoteUniqueId
        self.isConfirmed = isConfirmed
    }
}

public struct TGDriveManifestPart: Sendable, Codable, Equatable {
    public let index: Int
    public let filename: String
    public let plaintextSize: Int64
    public let uploadedSize: Int64
    public let plaintextSHA256: String
    public let uploadedSHA256: String
    public let telegramMessageId: Int64
    public let telegramRemoteUniqueId: String

    public init(
        index: Int,
        filename: String,
        plaintextSize: Int64,
        uploadedSize: Int64,
        plaintextSHA256: String,
        uploadedSHA256: String,
        telegramMessageId: Int64,
        telegramRemoteUniqueId: String
    ) {
        self.index = index
        self.filename = filename
        self.plaintextSize = plaintextSize
        self.uploadedSize = uploadedSize
        self.plaintextSHA256 = plaintextSHA256
        self.uploadedSHA256 = uploadedSHA256
        self.telegramMessageId = telegramMessageId
        self.telegramRemoteUniqueId = telegramRemoteUniqueId
    }
}

public struct TGDriveManifest: Sendable, Codable, Equatable {
    public static let currentSchema = "tgdrive.manifest.v1"
    public static let manifestFileSuffix = ".tgdrive.manifest.json"
    public static let inlineCaptionPrefix = "TGDRIVE_META_V1:"

    public let schema: String
    public let cloudUUID: String
    public let itemUUID: String
    public let photoLocalId: String?
    public let mediaKind: MediaKind
    public let originalFilename: String
    public let originalUTType: String
    public let originalSize: Int64
    public let originalSHA256: String
    public let creationDate: Date?
    public let uploadedAt: Date
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let durationSeconds: Double
    public let isArchived: Bool
    public let archiveFormat: String?
    public let isEncrypted: Bool
    public let encryption: EncryptionMetadata?
    public let partCount: Int
    public let parts: [TGDriveManifestPart]

    public init(
        schema: String = TGDriveManifest.currentSchema,
        cloudUUID: String,
        itemUUID: String,
        photoLocalId: String?,
        mediaKind: MediaKind,
        originalFilename: String,
        originalUTType: String,
        originalSize: Int64,
        originalSHA256: String,
        creationDate: Date?,
        uploadedAt: Date = Date(),
        pixelWidth: Int,
        pixelHeight: Int,
        durationSeconds: Double,
        isArchived: Bool,
        archiveFormat: String?,
        isEncrypted: Bool,
        encryption: EncryptionMetadata?,
        partCount: Int,
        parts: [TGDriveManifestPart]
    ) {
        self.schema = schema
        self.cloudUUID = cloudUUID
        self.itemUUID = itemUUID
        self.photoLocalId = photoLocalId
        self.mediaKind = mediaKind
        self.originalFilename = originalFilename
        self.originalUTType = originalUTType
        self.originalSize = originalSize
        self.originalSHA256 = originalSHA256
        self.creationDate = creationDate
        self.uploadedAt = uploadedAt
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.isArchived = isArchived
        self.archiveFormat = archiveFormat
        self.isEncrypted = isEncrypted
        self.encryption = encryption
        self.partCount = partCount
        self.parts = parts
    }

    public func validate(expectedCloudUUID: String?) -> Bool {
        guard schema == Self.currentSchema else { return false }
        guard UUID(uuidString: itemUUID) != nil else { return false }
        guard originalSize >= 0 else { return false }
        guard originalSHA256.count == 64 else { return false }
        guard partCount > 0 && parts.count == partCount else { return false }
        if let expectedCloudUUID, !expectedCloudUUID.isEmpty, cloudUUID.lowercased() != expectedCloudUUID.lowercased() {
            return false
        }
        let sortedIndices = parts.map(\.index).sorted()
        guard sortedIndices == Array(1...partCount) else { return false }
        for part in parts {
            guard part.uploadedSHA256.count == 64,
                  part.plaintextSHA256.count == 64,
                  part.telegramMessageId > 0,
                  !part.filename.contains(".."),
                  !part.filename.contains("/") else {
                return false
            }
        }
        if isEncrypted && encryption == nil {
            return false
        }
        return true
    }

    public static func encodeJSON(_ manifest: TGDriveManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(manifest)
    }

    public static func decodeJSON(_ data: Data) throws -> TGDriveManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(TGDriveManifest.self, from: data)
    }
}

public struct CloudItemRecord: Sendable, Equatable, Identifiable {
    public var id: String { itemUUID }
    public let itemUUID: String
    public let photoLocalId: String?
    public let mediaKind: MediaKind
    public let originalFilename: String
    public let originalUTType: String
    public let originalSize: Int64
    public let originalSHA256: String
    public let createdAt: Date?
    public let uploadedAt: Date
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let durationSeconds: Double
    public let isArchived: Bool
    public let isEncrypted: Bool
    public let encryption: EncryptionMetadata?
    public let manifestMessageId: Int64?
    public let manifestRemoteUniqueId: String?
    public let status: SyncItemStatus
    public let errorMessage: String?
    public let localDeletedAt: Date?
    public let partCount: Int
    public let totalUploadedBytes: Int64
    public let parts: [CloudPartRecord]

    public init(
        itemUUID: String,
        photoLocalId: String?,
        mediaKind: MediaKind,
        originalFilename: String,
        originalUTType: String,
        originalSize: Int64,
        originalSHA256: String,
        createdAt: Date?,
        uploadedAt: Date,
        pixelWidth: Int,
        pixelHeight: Int,
        durationSeconds: Double,
        isArchived: Bool,
        isEncrypted: Bool,
        encryption: EncryptionMetadata?,
        manifestMessageId: Int64?,
        manifestRemoteUniqueId: String?,
        status: SyncItemStatus,
        errorMessage: String?,
        localDeletedAt: Date?,
        partCount: Int,
        totalUploadedBytes: Int64,
        parts: [CloudPartRecord] = []
    ) {
        self.itemUUID = itemUUID
        self.photoLocalId = photoLocalId
        self.mediaKind = mediaKind
        self.originalFilename = originalFilename
        self.originalUTType = originalUTType
        self.originalSize = originalSize
        self.originalSHA256 = originalSHA256
        self.createdAt = createdAt
        self.uploadedAt = uploadedAt
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.isArchived = isArchived
        self.isEncrypted = isEncrypted
        self.encryption = encryption
        self.manifestMessageId = manifestMessageId
        self.manifestRemoteUniqueId = manifestRemoteUniqueId
        self.status = status
        self.errorMessage = errorMessage
        self.localDeletedAt = localDeletedAt
        self.partCount = partCount
        self.totalUploadedBytes = totalUploadedBytes
        self.parts = parts
    }

    public var isFullyVerifiedSynced: Bool {
        status == .synced
            && partCount > 0
            && parts.count == partCount
            && parts.allSatisfy { $0.isConfirmed && $0.telegramMessageId > 0 && !$0.telegramRemoteUniqueId.isEmpty }
    }
}

public struct CloudStatsSummary: Sendable, Equatable {
    public let syncedPhotosCount: Int
    public let syncedVideosCount: Int
    public let totalSyncedBytes: Int64
    public let encryptedItemsCount: Int

    public init(
        syncedPhotosCount: Int = 0,
        syncedVideosCount: Int = 0,
        totalSyncedBytes: Int64 = 0,
        encryptedItemsCount: Int = 0
    ) {
        self.syncedPhotosCount = syncedPhotosCount
        self.syncedVideosCount = syncedVideosCount
        self.totalSyncedBytes = totalSyncedBytes
        self.encryptedItemsCount = encryptedItemsCount
    }
}

// MARK: - Sync & Free Space Models

public struct SyncProgressSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let isPaused: Bool
    public let totalItems: Int
    public let completedItems: Int
    public let failedItems: Int
    public let skippedItems: Int
    public let currentItemFilename: String?
    public let currentItemStage: String?
    public let currentItemFraction: Double
    public let uploadedBytes: Int64
    public let totalBytes: Int64
    public let lastError: String?

    public init(
        isRunning: Bool = false,
        isPaused: Bool = false,
        totalItems: Int = 0,
        completedItems: Int = 0,
        failedItems: Int = 0,
        skippedItems: Int = 0,
        currentItemFilename: String? = nil,
        currentItemStage: String? = nil,
        currentItemFraction: Double = 0,
        uploadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        lastError: String? = nil
    ) {
        self.isRunning = isRunning
        self.isPaused = isPaused
        self.totalItems = totalItems
        self.completedItems = completedItems
        self.failedItems = failedItems
        self.skippedItems = skippedItems
        self.currentItemFilename = currentItemFilename
        self.currentItemStage = currentItemStage
        self.currentItemFraction = currentItemFraction
        self.uploadedBytes = uploadedBytes
        self.totalBytes = totalBytes
        self.lastError = lastError
    }

    public var overallFraction: Double {
        guard totalItems > 0 else { return 0 }
        let base = Double(completedItems + skippedItems)
        let active = isRunning ? min(max(currentItemFraction, 0), 1) : 0
        return min(max((base + active) / Double(totalItems), 0), 1)
    }
}

public struct FreeSpaceCandidate: Sendable, Equatable, Identifiable {
    public var id: String { item.itemUUID }
    public let item: CloudItemRecord
    public let photoLocalIdentifier: String
    public let estimatedReclaimableBytes: Int64
    public let verifiedInTelegram: Bool

    public init(
        item: CloudItemRecord,
        photoLocalIdentifier: String,
        estimatedReclaimableBytes: Int64,
        verifiedInTelegram: Bool
    ) {
        self.item = item
        self.photoLocalIdentifier = photoLocalIdentifier
        self.estimatedReclaimableBytes = estimatedReclaimableBytes
        self.verifiedInTelegram = verifiedInTelegram
    }
}

// MARK: - Proxy Models

public struct TGProxyConfiguration: Sendable, Codable, Equatable {
    public var isEnabled: Bool
    public var localPort: UInt16
    public var customWorkerDomain: String
    public var useTestDC: Bool

    public init(
        isEnabled: Bool = false,
        localPort: UInt16 = 14430,
        customWorkerDomain: String = "",
        useTestDC: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.localPort = localPort
        self.customWorkerDomain = customWorkerDomain
        self.useTestDC = useTestDC
    }
}

public enum ProxyRuntimeState: Sendable, Equatable {
    case disabled
    case starting
    case running(host: String, port: UInt16, activeConnections: Int, bytesUp: Int64, bytesDown: Int64)
    case failed(String)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    public var statusDescription: String {
        switch self {
        case .disabled:
            return TGL10n.tr("proxy.disabled")
        case .starting:
            return TGL10n.tr("proxy.starting")
        case .running(let host, let port, let active, _, _):
            return TGL10n.tr("proxy.running", host, Int64(port), Int64(active))
        case .failed(let reason):
            return TGL10n.tr("proxy.failed", reason)
        }
    }
}

// MARK: - Theme & Settings

public enum AppThemeMode: String, Sendable, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .system: return TGL10n.tr("theme.system")
        case .light: return TGL10n.tr("theme.light")
        case .dark: return TGL10n.tr("theme.dark")
        }
    }
}

// MARK: - Unified Error Domain

public enum TGDriveError: LocalizedError, Sendable, Equatable {
    case invalidAPICredentials
    case notAuthenticated
    case telegramError(code: Int, message: String)
    case floodWait(seconds: Int)
    case proxyRequiredButUnavailable(String)
    case proxyStartFailed(String)
    case cloudNotConnected
    case cloudDiscoveryAmbiguous([CloudChannelCandidate])
    case photoLibraryPermissionDenied
    case photoAssetExportFailed(String)
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)
    case fileTooLargeForTelegram(fileSize: Int64, maxAllowed: Int64)
    case encryptionPasswordRequired
    case invalidEncryptionPassword
    case encryptionFailed(String)
    case integrityCheckFailed(expected: String, actual: String)
    case archiveCorrupted(String)
    case unsafeArchivePath(String)
    case downloadFailed(String)
    case uploadFailed(String)
    case databaseError(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidAPICredentials:
            return TGL10n.tr("error.invalid_api_credentials")
        case .notAuthenticated:
            return TGL10n.tr("error.not_authenticated")
        case .telegramError(let code, let message):
            return TGL10n.tr("error.telegram", Int64(code), message)
        case .floodWait(let seconds):
            return TGL10n.tr("error.flood_wait", Int64(seconds))
        case .proxyRequiredButUnavailable(let detail):
            return TGL10n.tr("error.proxy_required_unavailable", detail)
        case .proxyStartFailed(let detail):
            return TGL10n.tr("error.proxy_start_failed", detail)
        case .cloudNotConnected:
            return TGL10n.tr("error.cloud_not_connected")
        case .cloudDiscoveryAmbiguous(let candidates):
            return TGL10n.tr("error.cloud_ambiguous", Int64(candidates.count))
        case .photoLibraryPermissionDenied:
            return TGL10n.tr("error.photo_permission_denied")
        case .photoAssetExportFailed(let detail):
            return TGL10n.tr("error.photo_export_failed", detail)
        case .insufficientDiskSpace(let req, let avail):
            return TGL10n.tr(
                "error.insufficient_disk_space",
                ByteCountFormatter.string(fromByteCount: req, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: avail, countStyle: .file)
            )
        case .fileTooLargeForTelegram(let size, let maxAllowed):
            return TGL10n.tr(
                "error.file_too_large",
                ByteCountFormatter.string(fromByteCount: size, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: maxAllowed, countStyle: .file)
            )
        case .encryptionPasswordRequired:
            return TGL10n.tr("error.encryption_password_required")
        case .invalidEncryptionPassword:
            return TGL10n.tr("error.invalid_encryption_password")
        case .encryptionFailed(let detail):
            return TGL10n.tr("error.encryption_failed", detail)
        case .integrityCheckFailed(let expected, let actual):
            return TGL10n.tr("error.integrity_failed", String(expected.prefix(12)), String(actual.prefix(12)))
        case .archiveCorrupted(let detail):
            return TGL10n.tr("error.archive_corrupted", detail)
        case .unsafeArchivePath(let path):
            return TGL10n.tr("error.unsafe_archive_path", path)
        case .downloadFailed(let detail):
            return TGL10n.tr("error.download_failed", detail)
        case .uploadFailed(let detail):
            return TGL10n.tr("error.upload_failed", detail)
        case .databaseError(let detail):
            return TGL10n.tr("error.database_error", detail)
        case .cancelled:
            return TGL10n.tr("error.cancelled")
        }
    }
}
