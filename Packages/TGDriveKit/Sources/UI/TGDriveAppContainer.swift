import Authentication
import CloudDiscovery
import CloudManager
import Combine
import DownloadManager
import EncryptionManager
import Foundation
import MetadataDatabase
import PhotoLibrary
import ProxyManager
import RecoveryManager
import Settings
import StorageManager
import SwiftUI
import SyncEngine
import TelegramClient
import TGDriveModels
import UploadManager

/// Central dependency container wiring all independent TGDrive modules cleanly.
@MainActor
public final class TGDriveAppContainer: ObservableObject {
    public let secretStore: KeychainStore
    public let directoryManager: AccountDirectoryManager
    public let proxyManager: ProxyManager
    public let telegramClient: TDLibTelegramClient
    public let authManager: AuthenticationManager
    public let discoveryService: CloudDiscoveryService
    public let cloudManager: CloudManager
    public let photoLibrary: PhotoLibraryService
    public let encryptionService: EncryptionService
    public let uploadManager: UploadManager
    public let downloadManager: DownloadManager
    public let syncEngine: SyncEngine
    public let recoveryManager: RecoveryManager
    public let settingsStore: SettingsStore

    private var activeDatabase: SQLiteMetadataDatabase?
    private var hasBootstrapped = false

    public init() {
        let keychain = KeychainStore()
        let directories = AccountDirectoryManager()

        // Persist a stable per-install 16-byte MTProto proxy secret in Keychain
        let persistedSecret: String?
        if let existing = try? keychain.getString(forKey: KeychainKey.localProxySecret), existing.count == 32 {
            persistedSecret = existing
        } else if let generated = try? MTProtoObfuscated2.generateRandomSecretHex() {
            try? keychain.setString(generated, forKey: KeychainKey.localProxySecret)
            persistedSecret = generated
        } else {
            persistedSecret = nil
        }

        let proxy = ProxyManager(secretHex: persistedSecret)
        let tgClient = TDLibTelegramClient(directoryManager: directories, secretStore: keychain)
        let auth = AuthenticationManager(
            telegramClient: tgClient,
            secretStore: keychain,
            directoryManager: directories,
            proxyManager: proxy
        )
        let discovery = CloudDiscoveryService(telegramClient: tgClient)
        let cloud = CloudManager(telegramClient: tgClient, discoveryService: discovery)
        let photos = PhotoLibraryService()
        let encryption = EncryptionService(secretStore: keychain)
        let uploader = UploadManager(
            telegramClient: tgClient,
            directoryManager: directories,
            encryptionService: encryption
        )
        let downloader = DownloadManager(
            telegramClient: tgClient,
            directoryManager: directories,
            encryptionService: encryption
        )
        let sync = SyncEngine(
            photoLibrary: photos,
            uploadManager: uploader,
            cloudManager: cloud,
            encryptionService: encryption,
            proxyManager: proxy,
            directoryManager: directories
        )
        let recovery = RecoveryManager(
            telegramClient: tgClient,
            cloudManager: cloud,
            downloadManager: downloader,
            photoLibrary: photos,
            directoryManager: directories
        )
        let settings = SettingsStore(
            encryptionService: encryption,
            directoryManager: directories,
            telegramClient: tgClient
        )

        self.secretStore = keychain
        self.directoryManager = directories
        self.proxyManager = proxy
        self.telegramClient = tgClient
        self.authManager = auth
        self.discoveryService = discovery
        self.cloudManager = cloud
        self.photoLibrary = photos
        self.encryptionService = encryption
        self.uploadManager = uploader
        self.downloadManager = downloader
        self.syncEngine = sync
        self.recoveryManager = recovery
        self.settingsStore = settings

        wireCallbacks()
    }

    public func bootstrap() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        directoryManager.purgeTempFiles(for: authManager.activeAccountKey)
        await authManager.restoreSessionIfAvailable()
    }

    public func handleBackgroundSyncTask() async {
        await syncEngine.runBackgroundSyncSlice()
    }

    public func handleSignOut(clearAPICredentials: Bool) async {
        syncEngine.stopAndReset()
        await encryptionService.clearAccountSecrets()
        if let db = activeDatabase {
            await db.close()
            activeDatabase = nil
        }
        cloudManager.attachDatabase(nil)
        cloudManager.resetState()
        syncEngine.configure(accountKey: "default", database: nil)
        recoveryManager.configure(accountKey: "default", database: nil)
        await authManager.signOut(clearCredentials: clearAPICredentials)
    }

    private func wireCallbacks() {
        // Propagate live proxy toggles straight into TDLib client (fail-closed)
        let clientRef = telegramClient
        proxyManager.onTransportChanged = { config, endpoint in
            do {
                try await clientRef.applyProxyTransport(proxyConfig: config, endpoint: endpoint)
            } catch {
                TGLog.warning("Container", "Proxy transport update reported error: \(error.localizedDescription)")
            }
        }

        // Bind account-isolated SQLite metadata DB and launch Cloud Discovery after MTProto login
        authManager.onAuthenticated = { [weak self] _, accountIdKey in
            guard let self else { return }
            await self.attachAccountWorkspace(accountKey: accountIdKey)
        }

        authManager.onSignedOut = { [weak self] in
            guard let self else { return }
            self.syncEngine.stopAndReset()
            self.cloudManager.resetState()
        }
    }

    private func attachAccountWorkspace(accountKey: String) async {
        directoryManager.purgeTempFiles(for: accountKey)

        if let prev = activeDatabase {
            await prev.close()
            activeDatabase = nil
        }

        do {
            let dbURL = try directoryManager.metadataDatabaseURL(for: accountKey)
            let db = try SQLiteMetadataDatabase(databaseURL: dbURL)
            self.activeDatabase = db

            cloudManager.attachDatabase(db)
            syncEngine.configure(accountKey: accountKey, database: db)
            syncEngine.maxConcurrentPhotoUploads = settingsStore.maxConcurrentPhotoUploads
            recoveryManager.configure(accountKey: accountKey, database: db)
            await settingsStore.refreshForAccount(accountKey)

            await cloudManager.ensureCloudReady()

            // If we reconnected to an existing cloud after reinstall (empty local DB), rebuild index automatically
            if case .ready(_, let needsRebuild) = cloudManager.setupState, needsRebuild {
                await recoveryManager.rebuildDatabaseFromTelegramCloud()
            } else {
                await recoveryManager.loadCloudItems()
            }
        } catch {
            TGLog.error("Container", "Failed to open account database: \(error.localizedDescription)")
        }
    }
}
