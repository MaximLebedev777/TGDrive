import Authentication
import CloudManager
import PhotoLibrary
import ProxyManager
import RecoveryManager
import Settings
import SwiftUI
import SyncEngine
import TGDriveModels
#if canImport(UIKit)
import UIKit
#endif

/// Minimalist commercial Apple-style Main Dashboard screen.
public struct HomeDashboardView: View {
    @ObservedObject private var container: TGDriveAppContainer
    @ObservedObject private var authManager: AuthenticationManager
    @ObservedObject private var cloudManager: CloudManager
    @ObservedObject private var photoLibrary: PhotoLibraryService
    @ObservedObject private var syncEngine: SyncEngine
    @ObservedObject private var settingsStore: SettingsStore
    @ObservedObject private var proxyManager: ProxyManager

    private let onOpenMyCloud: () -> Void

    @State private var showFreeSpaceSheet = false
    @State private var showUnlockEncryptionSheet = false
    @State private var unlockPassword = ""
    @State private var unlockError: String?
    @State private var requestedPhotoAccessOnce = false

    public init(container: TGDriveAppContainer, onOpenMyCloud: @escaping () -> Void) {
        self.container = container
        self._authManager = ObservedObject(wrappedValue: container.authManager)
        self._cloudManager = ObservedObject(wrappedValue: container.cloudManager)
        self._photoLibrary = ObservedObject(wrappedValue: container.photoLibrary)
        self._syncEngine = ObservedObject(wrappedValue: container.syncEngine)
        self._settingsStore = ObservedObject(wrappedValue: container.settingsStore)
        self._proxyManager = ObservedObject(wrappedValue: container.proxyManager)
        self.onOpenMyCloud = onOpenMyCloud
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    heroCloudHeader

                    // Persistent local proxy toggle visible directly on the Home Screen
                    PersistentProxyToggleBar(proxyManager: proxyManager)

                    // PhotoKit access notice if limited or revoked
                    photoPermissionBannerIfNeeded

                    // Live statistics grid
                    statsGrid

                    // Active Sync Progress card
                    if syncEngine.progress.isRunning || syncEngine.progress.currentItemStage != nil || syncEngine.progress.lastError != nil {
                        syncProgressCard
                    }

                    // Primary Actions: "Синхронизировать" & "Освободить место"
                    actionButtonsSection

                    // Quick link to "Моё облако"
                    myCloudShortcutCard
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("TGDrive")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                // Request PhotoKit permission ONLY upon first landing on Main Screen.
                // NEVER triggers automatic uploads!
                if !requestedPhotoAccessOnce {
                    requestedPhotoAccessOnce = true
                    _ = await photoLibrary.requestAccessIfNeeded()
                }
                await cloudManager.refreshStats()
            }
            .sheet(isPresented: $showFreeSpaceSheet) {
                FreeSpaceView(
                    recoveryManager: container.recoveryManager,
                    photoLibrary: container.photoLibrary
                )
            }
            .sheet(isPresented: $showUnlockEncryptionSheet) {
                unlockEncryptionSheet
            }
        }
    }

    // MARK: - Hero Header

    private var heroCloudHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                TGDriveLogoView(size: 54)
                VStack(alignment: .leading, spacing: 3) {
                    Text(cloudManager.activeBinding?.title ?? "TGDrive")
                        .font(.title2.weight(.bold))
                    Text("Your personal cloud, powered by Telegram.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                ConnectionStatusBadge(status: authManager.connectionStatus)
                Spacer()
                if settingsStore.isEncryptionEnabled {
                    Label(
                        settingsStore.isEncryptionUnlocked ? TGL10n.tr("home.aes_active") : TGL10n.tr("home.aes_locked"),
                        systemImage: settingsStore.isEncryptionUnlocked ? "lock.shield.fill" : "lock.fill"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(settingsStore.isEncryptionUnlocked ? .green : .orange)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill((settingsStore.isEncryptionUnlocked ? Color.green : Color.orange).opacity(0.14)))
                }
            }

            if let uuid = cloudManager.activeBinding?.cloudUUID {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption2)
                        .foregroundStyle(.blue)
                    Text(TGL10n.tr("home.cloud_id_prefix", String(uuid.prefix(13))))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let profile = authManager.currentProfile {
                        Text(profile.displayName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .tgCardStyle()
    }

    // MARK: - PhotoKit Permission Banner

    @ViewBuilder
    private var photoPermissionBannerIfNeeded: some View {
        switch photoLibrary.accessStatus {
        case .authorized:
            EmptyView()
        case .notDetermined:
            HStack(spacing: 12) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.title3)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text(TGL10n.tr("home.photos_perm_title"))
                        .font(.subheadline.weight(.semibold))
                    Text(TGL10n.tr("home.photos_perm_subtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(TGL10n.tr("home.allow")) {
                    Task { _ = await photoLibrary.requestAccessIfNeeded() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .tgCardStyle()

        case .limited:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle")
                        .foregroundStyle(.orange)
                    Text(TGL10n.tr("home.limited_title"))
                        .font(.subheadline.weight(.semibold))
                }
                Text(TGL10n.tr("home.limited_subtitle", Int64(photoLibrary.localPhotosCount), Int64(photoLibrary.localVideosCount)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button(TGL10n.tr("home.select_more_photos")) {
                        photoLibrary.presentLimitedLibraryPicker()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(TGL10n.tr("home.full_access")) {
                        photoLibrary.openSystemSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .tgCardStyle()

        case .denied, .restricted:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(TGL10n.tr("home.revoked_title"))
                        .font(.subheadline.weight(.semibold))
                }
                Text(TGL10n.tr("home.revoked_subtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(TGL10n.tr("home.open_ios_settings")) {
                    photoLibrary.openSystemSettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .tgCardStyle()
        }
    }

    // MARK: - Stats Cards

    private var statsGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        return LazyVGrid(columns: columns, spacing: 12) {
            StatTileView(
                title: TGL10n.tr("home.stat_photos"),
                value: "\(cloudManager.stats.syncedPhotosCount)",
                subtitle: TGL10n.tr("home.stat_on_iphone", Int64(photoLibrary.localPhotosCount)),
                icon: "photo.fill",
                tint: .blue
            )
            StatTileView(
                title: TGL10n.tr("home.stat_videos"),
                value: "\(cloudManager.stats.syncedVideosCount)",
                subtitle: TGL10n.tr("home.stat_on_iphone", Int64(photoLibrary.localVideosCount)),
                icon: "video.fill",
                tint: .indigo
            )
            StatTileView(
                title: TGL10n.tr("home.stat_cloud_size"),
                value: ByteFormatting.string(from: cloudManager.stats.totalSyncedBytes),
                subtitle: TGL10n.tr("home.stat_lossless"),
                icon: "externaldrive.fill",
                tint: .teal
            )
            StatTileView(
                title: TGL10n.tr("home.stat_encrypted"),
                value: "\(cloudManager.stats.encryptedItemsCount)",
                subtitle: "AES-256-GCM",
                icon: "lock.shield.fill",
                tint: .purple
            )
        }
    }

    // MARK: - Sync Progress Card

    private var syncProgressCard: some View {
        let snap = syncEngine.progress
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(
                    snap.isRunning
                        ? (snap.isPaused ? TGL10n.tr("home.sync_paused_title") : TGL10n.tr("home.sync_running_title"))
                        : TGL10n.tr("home.sync_status_title")
                )
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if snap.totalItems > 0 {
                    Text("\(snap.completedItems + snap.skippedItems)/\(snap.totalItems)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if snap.isRunning {
                ProgressView(value: snap.overallFraction)
                    .tint(.blue)
            }

            if let filename = snap.currentItemFilename {
                Text(filename)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }

            if let stage = snap.currentItemStage {
                Text(stage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let err = snap.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if snap.isRunning {
                HStack(spacing: 10) {
                    if snap.isPaused {
                        Button(TGL10n.tr("home.resume")) {
                            syncEngine.resumeSync()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button(TGL10n.tr("home.pause")) {
                            syncEngine.pauseSync()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button(TGL10n.tr("home.stop"), role: .destructive) {
                        syncEngine.cancelSync()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tgCardStyle()
    }

    // MARK: - Primary Action Buttons

    private var actionButtonsSection: some View {
        VStack(spacing: 12) {
            Button {
                triggerSyncTapped()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: syncEngine.progress.isRunning ? "arrow.triangle.2.circlepath" : "icloud.and.arrow.up.fill")
                        .font(.headline)
                    Text(syncEngine.progress.isRunning ? TGL10n.tr("home.sync_in_progress") : TGL10n.tr("home.sync_button"))
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .disabled(syncEngine.progress.isRunning || !photoLibrary.accessStatus.canReadPhotos)

            Button {
                showFreeSpaceSheet = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.headline)
                    Text(TGL10n.tr("home.free_space_button"))
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            .buttonStyle(.bordered)
            .tint(.primary)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .disabled(syncEngine.progress.isRunning || !photoLibrary.accessStatus.canReadPhotos)
        }
    }

    private var myCloudShortcutCard: some View {
        Button(action: onOpenMyCloud) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.blue.opacity(0.14))
                        .frame(width: 42, height: 42)
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.blue)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(TGL10n.tr("home.my_cloud_title"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(TGL10n.tr("home.my_cloud_subtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
            }
            .tgCardStyle()
        }
        .buttonStyle(.plain)
    }

    // MARK: - Unlock Encryption Modal

    private var unlockEncryptionSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Text(TGL10n.tr("home.unlock_enc_desc"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    SecureField(TGL10n.tr("home.unlock_enc_placeholder"), text: $unlockPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let unlockError {
                    Section {
                        Text(unlockError)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle(TGL10n.tr("home.unlock_enc_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(TGL10n.tr("common.cancel")) {
                        unlockPassword = ""
                        unlockError = nil
                        showUnlockEncryptionSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(TGL10n.tr("auth.continue")) {
                        Task {
                            do {
                                try await settingsStore.unlockEncryption(password: unlockPassword)
                                unlockPassword = ""
                                unlockError = nil
                                showUnlockEncryptionSheet = false
                                syncEngine.startSync()
                            } catch {
                                unlockError = error.localizedDescription
                            }
                        }
                    }
                    .disabled(unlockPassword.isEmpty)
                }
            }
        }
    }

    private func triggerSyncTapped() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
        if settingsStore.isEncryptionEnabled && !settingsStore.isEncryptionUnlocked {
            showUnlockEncryptionSheet = true
            return
        }
        syncEngine.maxConcurrentPhotoUploads = settingsStore.maxConcurrentPhotoUploads
        syncEngine.startSync()
    }
}

private struct StatTileView: View {
    let title: String
    let value: String
    let subtitle: String
    let icon: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                Spacer()
            }
            Text(value)
                .font(.title3.weight(.bold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tgCardStyle()
    }
}
