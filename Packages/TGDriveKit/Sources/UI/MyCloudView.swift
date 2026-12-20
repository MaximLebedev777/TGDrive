import CloudManager
import RecoveryManager
import Settings
import SwiftUI
import TGDriveModels

/// "Моё облако": Browse cloud photos & videos, rebuild index from Telegram after reinstall,
/// download & verify SHA-256, decrypt AES-256-GCM, unpack ZIP64 video volumes, and restore originals to Photos.
public struct MyCloudView: View {
    @ObservedObject private var recoveryManager: RecoveryManager
    @ObservedObject private var cloudManager: CloudManager
    @ObservedObject private var settingsStore: SettingsStore

    @State private var searchText: String = ""
    @State private var selectedFilter: CloudFilter = .all
    @State private var itemAwaitingPassword: CloudItemRecord?
    @State private var decryptPasswordInput: String = ""
    @State private var restoredBannerText: String?

    private enum CloudFilter: String, CaseIterable, Identifiable {
        case all
        case photos
        case videos
        case encrypted

        var id: String { rawValue }

        var localizedTitle: String {
            switch self {
            case .all: return TGL10n.tr("mycloud.filter.all")
            case .photos: return TGL10n.tr("mycloud.filter.photos")
            case .videos: return TGL10n.tr("mycloud.filter.videos")
            case .encrypted: return TGL10n.tr("mycloud.filter.encrypted")
            }
        }
    }

    public init(
        recoveryManager: RecoveryManager,
        cloudManager: CloudManager,
        settingsStore: SettingsStore
    ) {
        self.recoveryManager = recoveryManager
        self.cloudManager = cloudManager
        self.settingsStore = settingsStore
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(TGL10n.tr("mycloud.filter"), selection: $selectedFilter) {
                    ForEach(CloudFilter.allCases) { filter in
                        Text(filter.localizedTitle).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if recoveryManager.isRebuildingIndex {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(recoveryManager.rebuildStatusMessage ?? TGL10n.tr("mycloud.rebuilding_default"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }

                if let restoredBannerText {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(restoredBannerText)
                            .font(.caption)
                        Spacer()
                        Button(TGL10n.tr("common.ok")) { self.restoredBannerText = nil }
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.green.opacity(0.12))
                }

                if let err = recoveryManager.lastError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.red.opacity(0.1))
                }

                if filteredItems.isEmpty {
                    ScrollView {
                        TGEmptyStateView(
                            systemImage: "icloud.slash",
                            title: TGL10n.tr("mycloud.empty_title"),
                            subtitle: TGL10n.tr("mycloud.empty_subtitle"),
                            actionTitle: TGL10n.tr("mycloud.rebuild_action"),
                            action: {
                                Task { await recoveryManager.rebuildDatabaseFromTelegramCloud() }
                            }
                        )
                    }
                } else {
                    List {
                        ForEach(filteredItems) { item in
                            CloudItemRowView(
                                item: item,
                                isRestoring: recoveryManager.activeRestoreItemUUID == item.itemUUID,
                                restoreStage: recoveryManager.restoreStage,
                                restoreFraction: recoveryManager.restoreFraction,
                                onRestore: {
                                    handleRestoreTap(item: item)
                                }
                            )
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(TGL10n.tr("mycloud.title"))
            .searchable(text: $searchText, prompt: TGL10n.tr("mycloud.search_prompt"))
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await recoveryManager.rebuildDatabaseFromTelegramCloud() }
                    } label: {
                        Label(TGL10n.tr("mycloud.refresh_telegram"), systemImage: "arrow.clockwise.icloud")
                    }
                    .disabled(recoveryManager.isRebuildingIndex)
                }
            }
            .task {
                await recoveryManager.loadCloudItems()
            }
            .sheet(item: $itemAwaitingPassword) { item in
                NavigationStack {
                    Form {
                        Section {
                            Text(TGL10n.tr("mycloud.decrypt_prompt", item.originalFilename))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            SecureField(TGL10n.tr("mycloud.decrypt_placeholder"), text: $decryptPasswordInput)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                    .navigationTitle(TGL10n.tr("mycloud.decrypt_title"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(TGL10n.tr("common.cancel")) {
                                decryptPasswordInput = ""
                                itemAwaitingPassword = nil
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(TGL10n.tr("mycloud.decrypt_button")) {
                                let pwd = decryptPasswordInput
                                decryptPasswordInput = ""
                                itemAwaitingPassword = nil
                                Task {
                                    let ok = await recoveryManager.restoreItemToPhotos(item, decryptionPassword: pwd)
                                    if ok {
                                        restoredBannerText = TGL10n.tr("mycloud.restored_saved", item.originalFilename)
                                    }
                                }
                            }
                            .disabled(decryptPasswordInput.isEmpty)
                        }
                    }
                }
            }
        }
    }

    private var filteredItems: [CloudItemRecord] {
        recoveryManager.cloudItems.filter { item in
            switch selectedFilter {
            case .all: break
            case .photos: if item.mediaKind != .photo { return false }
            case .videos: if item.mediaKind != .video { return false }
            case .encrypted: if !item.isEncrypted { return false }
            }
            if !searchText.isEmpty {
                return item.originalFilename.localizedCaseInsensitiveContains(searchText)
            }
            return true
        }
    }

    private func handleRestoreTap(item: CloudItemRecord) {
        restoredBannerText = nil
        if item.isEncrypted && !settingsStore.isEncryptionUnlocked {
            itemAwaitingPassword = item
            return
        }
        Task {
            let ok = await recoveryManager.restoreItemToPhotos(item)
            if ok {
                restoredBannerText = TGL10n.tr("mycloud.restored_success", item.originalFilename)
            }
        }
    }
}

private struct CloudItemRowView: View {
    let item: CloudItemRecord
    let isRestoring: Bool
    let restoreStage: String?
    let restoreFraction: Double
    let onRestore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill((item.mediaKind == .video ? Color.indigo : Color.blue).opacity(0.14))
                        .frame(width: 42, height: 42)
                    Image(systemName: item.mediaKind == .video ? "film.fill" : "photo.fill")
                        .foregroundStyle(item.mediaKind == .video ? .indigo : .blue)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(item.originalFilename)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if item.isEncrypted {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.purple)
                        }
                    }

                    HStack(spacing: 8) {
                        Text(ByteFormatting.string(from: item.originalSize))
                        Text("·")
                        Text(item.uploadedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    HStack(spacing: 6) {
                        if item.isArchived {
                            Text(TGL10n.tr("mycloud.zip_parts", Int64(item.partCount)))
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.indigo.opacity(0.12)))
                                .foregroundStyle(.indigo)
                        }
                        if item.localDeletedAt != nil {
                            Text(TGL10n.tr("mycloud.cloud_only"))
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.teal.opacity(0.12)))
                                .foregroundStyle(.teal)
                        }
                    }
                }

                Spacer()

                if isRestoring {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button(action: onRestore) {
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.title3)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(TGL10n.tr("mycloud.download_a11y"))
                }
            }

            if isRestoring {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: restoreFraction)
                        .tint(.blue)
                    if let restoreStage {
                        Text(restoreStage)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}
