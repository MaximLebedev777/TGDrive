import PhotoLibrary
import RecoveryManager
import SwiftUI
import TGDriveModels

/// Safe "Освободить место" (Free Up Space) flow:
/// Verifies every part and manifest online in Telegram before permitting deletion of ONLY
/// local PhotoKit copies after explicit user confirmation.
public struct FreeSpaceView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var recoveryManager: RecoveryManager
    @ObservedObject private var photoLibrary: PhotoLibraryService

    @State private var selectedIds: Set<String> = []
    @State private var showDeleteConfirmation = false
    @State private var isDeleting = false
    @State private var completionMessage: String?

    public init(recoveryManager: RecoveryManager, photoLibrary: PhotoLibraryService) {
        self.recoveryManager = recoveryManager
        self.photoLibrary = photoLibrary
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Safety guarantee banner
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.title3)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Безопасная очистка памяти iPhone")
                            .font(.subheadline.weight(.semibold))
                        Text("Удаляются только локальные копии из Photos, чьи оригиналы и все части подтверждены в вашем Telegram-канале TGDrive. Файлы в Telegram не удаляются.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.1))

                if let completionMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(.blue)
                        Text(completionMessage)
                            .font(.footnote.weight(.medium))
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.blue.opacity(0.12))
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
                    .padding(12)
                    .background(Color.red.opacity(0.1))
                }

                if recoveryManager.isScanningFreeSpace {
                    VStack(spacing: 14) {
                        Spacer()
                        ProgressView(value: recoveryManager.freeSpaceScanProgress)
                            .padding(.horizontal, 40)
                        Text("Проверка целостности объектов в Telegram…")
                            .font(.headline)
                        Text("Убеждаемся, что оригиналы, manifest и все части доступны в облаке.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Spacer()
                    }
                } else if recoveryManager.freeSpaceCandidates.isEmpty {
                    ScrollView {
                        TGEmptyStateView(
                            systemImage: "checkmark.circle",
                            title: "Нет объектов для очистки",
                            subtitle: "Все синхронизированные файлы либо уже удалены локально, либо ещё ожидают полной проверки в облаке.",
                            actionTitle: "Проверить снова",
                            action: {
                                Task { await runScan() }
                            }
                        )
                    }
                } else {
                    List {
                        Section {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Можно освободить")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(ByteFormatting.string(from: selectedReclaimableBytes))
                                        .font(.title2.weight(.bold).monospacedDigit())
                                }
                                Spacer()
                                Button(allSelected ? "Снять все" : "Выбрать все") {
                                    if allSelected {
                                        selectedIds.removeAll()
                                    } else {
                                        selectedIds = Set(recoveryManager.freeSpaceCandidates.map(\.id))
                                    }
                                }
                                .font(.footnote.weight(.semibold))
                            }
                            .padding(.vertical, 4)
                        }

                        Section("Подтверждённые объекты (\(recoveryManager.freeSpaceCandidates.count))") {
                            ForEach(recoveryManager.freeSpaceCandidates) { candidate in
                                Button {
                                    toggleSelection(candidate.id)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: selectedIds.contains(candidate.id) ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(selectedIds.contains(candidate.id) ? .blue : .secondary)

                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(candidate.item.originalFilename)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            HStack(spacing: 6) {
                                                Text(candidate.item.mediaKind.localizedTitle)
                                                Text("·")
                                                Text(ByteFormatting.string(from: candidate.estimatedReclaimableBytes))
                                                if candidate.item.partCount > 1 {
                                                    Text("· \(candidate.item.partCount) ч. проверены")
                                                }
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "checkmark.icloud.fill")
                                            .foregroundStyle(.green)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)

                    // Bottom confirm bar
                    VStack(spacing: 8) {
                        Button(role: .destructive) {
                            showDeleteConfirmation = true
                        } label: {
                            HStack {
                                if isDeleting { ProgressView().tint(.white) }
                                Text("Удалить локальные копии (\(selectedIds.count))")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(selectedIds.isEmpty || isDeleting)
                    }
                    .padding(16)
                    .background(.ultraThinMaterial)
                }
            }
            .navigationTitle("Освободить место")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
            .task {
                await runScan()
            }
            .alert("Удалить локальные оригиналы?", isPresented: $showDeleteConfirmation) {
                Button("Отмена", role: .cancel) {}
                Button("Удалить с iPhone", role: .destructive) {
                    Task { await performConfirmedDeletion() }
                }
            } message: {
                Text("Будет удалено \(selectedIds.count) объект(ов) из медиатеки iPhone (~\(ByteFormatting.string(from: selectedReclaimableBytes))). Оригиналы останутся в вашем облаке TGDrive в Telegram. iOS также запросит системное подтверждение.")
            }
        }
    }

    private var allSelected: Bool {
        !recoveryManager.freeSpaceCandidates.isEmpty && selectedIds.count == recoveryManager.freeSpaceCandidates.count
    }

    private var selectedCandidates: [FreeSpaceCandidate] {
        recoveryManager.freeSpaceCandidates.filter { selectedIds.contains($0.id) }
    }

    private var selectedReclaimableBytes: Int64 {
        selectedCandidates.reduce(Int64(0)) { $0 + $1.estimatedReclaimableBytes }
    }

    private func toggleSelection(_ id: String) {
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }

    private func runScan() async {
        await recoveryManager.scanFreeSpaceCandidates()
        selectedIds = Set(recoveryManager.freeSpaceCandidates.map(\.id))
    }

    private func performConfirmedDeletion() async {
        isDeleting = true
        defer { isDeleting = false }
        let targets = selectedCandidates
        let bytes = selectedReclaimableBytes
        let deletedCount = await recoveryManager.deleteVerifiedLocalCopies(candidates: targets)
        if deletedCount > 0 {
            selectedIds.removeAll()
            completionMessage = "Удалено \(deletedCount) локальных файлов (~\(ByteFormatting.string(from: bytes))). Оригиналы сохранены в Telegram."
        }
    }
}
