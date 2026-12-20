import Combine
import EncryptionManager
import Foundation
import MetadataDatabase
import ProxyManager
import StorageManager
import TelegramClient
import TGDriveModels

/// Observable settings store managing theme, encryption state, upload concurrency,
/// proxy preferences, and maintenance actions.
@MainActor
public final class SettingsStore: ObservableObject {
    @Published public var themeMode: AppThemeMode {
        didSet {
            UserDefaults.standard.set(themeMode.rawValue, forKey: Self.themeKey)
        }
    }
    @Published public var maxConcurrentPhotoUploads: Int {
        didSet {
            let clamped = max(1, min(3, maxConcurrentPhotoUploads))
            if clamped != maxConcurrentPhotoUploads {
                maxConcurrentPhotoUploads = clamped
            }
            UserDefaults.standard.set(clamped, forKey: Self.concurrencyKey)
        }
    }
    @Published public private(set) var isEncryptionEnabled: Bool = false
    @Published public private(set) var isEncryptionUnlocked: Bool = false
    @Published public private(set) var effectiveTelegramFileLimitBytes: Int64 = 2_000_000_000
    @Published public private(set) var availableDiskSpaceBytes: Int64 = 0
    @Published public private(set) var statusBannerMessage: String?

    private static let themeKey = "tgdrive.ui.theme_mode"
    private static let concurrencyKey = "tgdrive.sync.photo_concurrency"

    private let encryptionService: EncryptionService
    private let directoryManager: AccountDirectoryManager
    private let telegramClient: any TelegramClientProtocol
    private var accountKey: String = "default"

    public init(
        encryptionService: EncryptionService,
        directoryManager: AccountDirectoryManager,
        telegramClient: any TelegramClientProtocol
    ) {
        self.encryptionService = encryptionService
        self.directoryManager = directoryManager
        self.telegramClient = telegramClient

        let savedTheme = UserDefaults.standard.string(forKey: Self.themeKey)
            .flatMap(AppThemeMode.init(rawValue:)) ?? .system
        self.themeMode = savedTheme

        let savedConcurrency = UserDefaults.standard.integer(forKey: Self.concurrencyKey)
        self.maxConcurrentPhotoUploads = savedConcurrency > 0 ? max(1, min(3, savedConcurrency)) : 2
        self.availableDiskSpaceBytes = directoryManager.availableDiskSpaceBytes()
    }

    public func refreshForAccount(_ accountKey: String) async {
        self.accountKey = accountKey
        await encryptionService.switchAccount(accountKey)
        await refreshEncryptionState()
        effectiveTelegramFileLimitBytes = await telegramClient.effectiveMaxUploadFileSizeBytes()
        availableDiskSpaceBytes = directoryManager.availableDiskSpaceBytes()
    }

    public func refreshEncryptionState() async {
        isEncryptionEnabled = await encryptionService.isEncryptionEnabled
        isEncryptionUnlocked = await encryptionService.isUnlockedForSession
    }

    public func enableEncryption(password: String) async throws {
        try await encryptionService.enableEncryption(withPassword: password)
        await refreshEncryptionState()
        statusBannerMessage = TGL10n.tr("settings.status_enc_enabled")
    }

    public func unlockEncryption(password: String) async throws {
        try await encryptionService.unlock(password: password)
        await refreshEncryptionState()
        statusBannerMessage = TGL10n.tr("settings.status_enc_unlocked")
    }

    public func disableEncryption() async {
        await encryptionService.disableEncryption()
        await refreshEncryptionState()
        statusBannerMessage = TGL10n.tr("settings.status_enc_disabled")
    }

    public func lockEncryptionSession() async {
        await encryptionService.lockSession()
        await refreshEncryptionState()
    }

    public func purgeLocalTemporaryFiles() {
        directoryManager.purgeAccountTemporaryAndDownloadCaches(for: accountKey)
        availableDiskSpaceBytes = directoryManager.availableDiskSpaceBytes()
        statusBannerMessage = TGL10n.tr("settings.status_cache_cleared")
    }
}
