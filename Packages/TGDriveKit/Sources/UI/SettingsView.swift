import Authentication
import CloudManager
import PhotoLibrary
import ProxyManager
import RecoveryManager
import Settings
import SwiftUI
import TGDriveModels

/// Full Settings screen: Account info, persistent Local Proxy toggle & tg-ws-proxy config,
/// AES-256-GCM encryption switch with mandatory password-loss warning, PhotoKit permissions,
/// sync tuning, theme selection, database rebuild, cache cleanup, and sign-out.
public struct SettingsView: View {
    @ObservedObject private var container: TGDriveAppContainer
    @ObservedObject private var authManager: AuthenticationManager
    @ObservedObject private var cloudManager: CloudManager
    @ObservedObject private var proxyManager: ProxyManager
    @ObservedObject private var settingsStore: SettingsStore
    @ObservedObject private var photoLibrary: PhotoLibraryService

    @State private var showEncryptionWarning = false
    @State private var showSetPasswordSheet = false
    @State private var showUnlockSheet = false
    @State private var showSignOutAlert = false

    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var unlockPassword = ""
    @State private var passwordError: String?

    @State private var workerDomainDraft = ""
    @State private var localPortDraft = ""

    public init(container: TGDriveAppContainer) {
        self.container = container
        self._authManager = ObservedObject(wrappedValue: container.authManager)
        self._cloudManager = ObservedObject(wrappedValue: container.cloudManager)
        self._proxyManager = ObservedObject(wrappedValue: container.proxyManager)
        self._settingsStore = ObservedObject(wrappedValue: container.settingsStore)
        self._photoLibrary = ObservedObject(wrappedValue: container.photoLibrary)
    }

    public var body: some View {
        NavigationStack {
            Form {
                // 1. Account & Cloud Section
                Section("Аккаунт и облако") {
                    if let profile = authManager.currentProfile {
                        LabeledContent("Пользователь", value: profile.displayName)
                        if let username = profile.username {
                            LabeledContent("Username", value: "@\(username)")
                        }
                        LabeledContent("Лимит файла Telegram", value: ByteFormatting.string(from: settingsStore.effectiveTelegramFileLimitBytes))
                    }
                    if let binding = cloudManager.activeBinding {
                        LabeledContent("Канал облака", value: binding.title)
                        LabeledContent("TGDrive UUID", value: String(binding.cloudUUID.prefix(18)) + "…")
                    }
                }

                // 2. Local Proxy Section (Always visible switch + native tg-ws-proxy parameters)
                Section {
                    PersistentProxyToggleBar(proxyManager: proxyManager)
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                        .listRowBackground(Color.clear)

                    if case .running(let host, let port, let active, let up, let down) = proxyManager.runtimeState {
                        LabeledContent("Адрес (loopback)", value: "\(host):\(port)")
                        LabeledContent("Активных туннелей", value: "\(active)")
                        LabeledContent("Трафик", value: "↑ \(ByteFormatting.string(from: up)) / ↓ \(ByteFormatting.string(from: down))")
                    }

                    HStack {
                        Text("Локальный порт")
                        Spacer()
                        TextField("14430", text: $localPortDraft)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                        Button("Применить") {
                            if let parsed = UInt16(localPortDraft), parsed >= 1024 {
                                Task { await proxyManager.updateLocalPort(parsed) }
                            }
                        }
                        .font(.caption.weight(.semibold))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Опциональный Cloudflare Worker WSS-домен")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            TextField("example.workers.dev (необязательно)", text: $workerDomainDraft)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("Сохранить") {
                                Task { await proxyManager.updateCustomWorkerDomain(workerDomainDraft) }
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                } header: {
                    Text("Локальный прокси (tg-ws-proxy)")
                } footer: {
                    Text("Встроенный в процесс TGDrive MTProto→WSS прокси на 127.0.0.1. Не использует iOS VPN API и не перенаправляет трафик других приложений. При активном прокси прямое подключение запрещено.")
                }

                // 3. AES-256-GCM Encryption Section
                Section {
                    Toggle("Шифровать файлы паролем", isOn: Binding(
                        get: { settingsStore.isEncryptionEnabled },
                        set: { newValue in
                            if newValue {
                                showEncryptionWarning = true
                            } else {
                                Task { await settingsStore.disableEncryption() }
                            }
                        }
                    ))

                    if settingsStore.isEncryptionEnabled {
                        HStack {
                            Label(
                                settingsStore.isEncryptionUnlocked ? "Сессия разблокирована" : "Требуется ввод пароля",
                                systemImage: settingsStore.isEncryptionUnlocked ? "lock.open.fill" : "lock.fill"
                            )
                            .foregroundStyle(settingsStore.isEncryptionUnlocked ? .green : .orange)
                            Spacer()
                            if settingsStore.isEncryptionUnlocked {
                                Button("Заблокировать") {
                                    Task { await settingsStore.lockEncryptionSession() }
                                }
                                .font(.caption.weight(.semibold))
                            } else {
                                Button("Разблокировать") {
                                    passwordError = nil
                                    showUnlockSheet = true
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }
                    }
                } header: {
                    Text("Шифрование AES-256-GCM")
                } footer: {
                    Text("Шифрование выполняется на устройстве ДО отправки в Telegram (AES-256-GCM + Argon2id + уникальные соль и nonce). Пароль не хранится в открытом виде. При потере пароля восстановить зашифрованные файлы невозможно.")
                }

                // 4. Media Library & Sync Section
                Section {
                    LabeledContent("Доступ к Photos", value: photoLibrary.accessStatus.localizedTitle)
                    if photoLibrary.accessStatus == .limited {
                        Button("Изменить выбранные фото") {
                            photoLibrary.presentLimitedLibraryPicker()
                        }
                    }
                    Button("Открыть настройки разрешений iOS") {
                        photoLibrary.openSystemSettings()
                    }

                    Stepper(
                        "Параллельных загрузок фото: \(settingsStore.maxConcurrentPhotoUploads)",
                        value: $settingsStore.maxConcurrentPhotoUploads,
                        in: 1...3
                    )
                } header: {
                    Text("Медиатека и синхронизация")
                } footer: {
                    Text("Крупные видео (>1 GiB) автоматически упаковываются в потоковый ZIP64 (Store) и делятся на части с SHA-256 manifest. Фоновое выполнение iOS (BGProcessingTask) зависит от системных ограничений iOS — для больших архивов держите приложение открытым.")
                }

                // 5. Appearance
                Section("Оформление") {
                    Picker("Тема приложения", selection: $settingsStore.themeMode) {
                        ForEach(AppThemeMode.allCases) { mode in
                            Text(mode.localizedTitle).tag(mode)
                        }
                    }
                }

                // 6. Maintenance & Recovery
                Section("Обслуживание и хранилище") {
                    LabeledContent("Свободно на iPhone", value: ByteFormatting.string(from: settingsStore.availableDiskSpaceBytes))

                    Button("Восстановить базу из Telegram-канала") {
                        Task { await container.recoveryManager.rebuildDatabaseFromTelegramCloud() }
                    }

                    Button("Очистить временные файлы и кэш") {
                        settingsStore.purgeLocalTemporaryFiles()
                    }

                    if let banner = settingsStore.statusBannerMessage {
                        Text(banner)
                            .font(.caption)
                            .foregroundStyle(.blue)
                    }
                }

                // 7. Sign Out
                Section {
                    Button("Выйти из аккаунта Telegram", role: .destructive) {
                        showSignOutAlert = true
                    }
                }
            }
            .navigationTitle("Настройки")
            .onAppear {
                workerDomainDraft = proxyManager.configuration.customWorkerDomain
                localPortDraft = String(proxyManager.configuration.localPort)
            }
            .alert("Важно: потеря пароля необратима", isPresented: $showEncryptionWarning) {
                Button("Отмена", role: .cancel) {}
                Button("Понятно, задать пароль") {
                    newPassword = ""
                    confirmPassword = ""
                    passwordError = nil
                    showSetPasswordSheet = true
                }
            } message: {
                Text("TGDrive использует сквозное шифрование AES-256-GCM с Argon2id на вашем устройстве. Если вы забудете пароль, расшифровать загруженные файлы будет невозможно — ни TGDrive, ни Telegram не смогут их восстановить.")
            }
            .alert("Выйти из аккаунта?", isPresented: $showSignOutAlert) {
                Button("Отмена", role: .cancel) {}
                Button("Выйти (сохранить API ключи)", role: .destructive) {
                    Task { await container.handleSignOut(clearAPICredentials: false) }
                }
                Button("Выйти и удалить API ключи", role: .destructive) {
                    Task { await container.handleSignOut(clearAPICredentials: true) }
                }
            } message: {
                Text("Локальные данные сессии и ключи в Keychain будут удалены с устройства. Ваши файлы в приватном Telegram-канале TGDrive останутся нетронутыми.")
            }
            .sheet(isPresented: $showSetPasswordSheet) {
                setEncryptionPasswordSheet
            }
            .sheet(isPresented: $showUnlockSheet) {
                unlockEncryptionSheet
            }
        }
    }

    private var setEncryptionPasswordSheet: some View {
        NavigationStack {
            Form {
                Section("Новый пароль шифрования") {
                    SecureField("Минимум 6 символов", text: $newPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Повторите пароль", text: $confirmPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let passwordError {
                    Section {
                        Text(passwordError)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("Задать пароль AES-256")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { showSetPasswordSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Включить") {
                        guard newPassword.count >= 6 else {
                            passwordError = "Пароль должен содержать минимум 6 символов."
                            return
                        }
                        guard newPassword == confirmPassword else {
                            passwordError = "Пароли не совпадают."
                            return
                        }
                        let pwd = newPassword
                        Task {
                            do {
                                try await settingsStore.enableEncryption(password: pwd)
                                newPassword = ""
                                confirmPassword = ""
                                showSetPasswordSheet = false
                            } catch {
                                passwordError = error.localizedDescription
                            }
                        }
                    }
                }
            }
        }
    }

    private var unlockEncryptionSheet: some View {
        NavigationStack {
            Form {
                Section("Введите пароль шифрования") {
                    SecureField("Пароль AES-256", text: $unlockPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let passwordError {
                    Section {
                        Text(passwordError)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("Разблокировать")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { showUnlockSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Разблокировать") {
                        let pwd = unlockPassword
                        Task {
                            do {
                                try await settingsStore.unlockEncryption(password: pwd)
                                unlockPassword = ""
                                showUnlockSheet = false
                            } catch {
                                passwordError = error.localizedDescription
                            }
                        }
                    }
                    .disabled(unlockPassword.isEmpty)
                }
            }
        }
    }
}
