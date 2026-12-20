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
                Section(TGL10n.tr("settings.section_account")) {
                    if let profile = authManager.currentProfile {
                        LabeledContent(TGL10n.tr("settings.user"), value: profile.displayName)
                        if let username = profile.username {
                            LabeledContent(TGL10n.tr("settings.username"), value: "@\(username)")
                        }
                        LabeledContent(TGL10n.tr("settings.telegram_file_limit"), value: ByteFormatting.string(from: settingsStore.effectiveTelegramFileLimitBytes))
                    }
                    if let binding = cloudManager.activeBinding {
                        LabeledContent(TGL10n.tr("settings.cloud_channel"), value: binding.title)
                        LabeledContent(TGL10n.tr("settings.cloud_uuid"), value: String(binding.cloudUUID.prefix(18)) + "…")
                    }
                }

                // 2. Local Proxy Section (Always visible switch + native tg-ws-proxy parameters)
                Section {
                    PersistentProxyToggleBar(proxyManager: proxyManager)
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                        .listRowBackground(Color.clear)

                    if case .running(let host, let port, let active, let up, let down) = proxyManager.runtimeState {
                        LabeledContent(TGL10n.tr("settings.proxy_address"), value: "\(host):\(port)")
                        LabeledContent(TGL10n.tr("settings.proxy_tunnels"), value: "\(active)")
                        LabeledContent(TGL10n.tr("settings.proxy_traffic"), value: "↑ \(ByteFormatting.string(from: up)) / ↓ \(ByteFormatting.string(from: down))")
                    }

                    HStack {
                        Text(TGL10n.tr("settings.proxy_port"))
                        Spacer()
                        TextField("14430", text: $localPortDraft)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                        Button(TGL10n.tr("settings.apply")) {
                            if let parsed = UInt16(localPortDraft), parsed >= 1024 {
                                Task { await proxyManager.updateLocalPort(parsed) }
                            }
                        }
                        .font(.caption.weight(.semibold))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(TGL10n.tr("settings.worker_domain_label"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            TextField(TGL10n.tr("settings.worker_domain_placeholder"), text: $workerDomainDraft)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button(TGL10n.tr("settings.save")) {
                                Task { await proxyManager.updateCustomWorkerDomain(workerDomainDraft) }
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                } header: {
                    Text(TGL10n.tr("settings.section_proxy"))
                } footer: {
                    Text(TGL10n.tr("settings.proxy_footer"))
                }

                // 3. AES-256-GCM Encryption Section
                Section {
                    Toggle(TGL10n.tr("settings.encrypt_toggle"), isOn: Binding(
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
                                settingsStore.isEncryptionUnlocked ? TGL10n.tr("settings.enc_unlocked") : TGL10n.tr("settings.enc_locked"),
                                systemImage: settingsStore.isEncryptionUnlocked ? "lock.open.fill" : "lock.fill"
                            )
                            .foregroundStyle(settingsStore.isEncryptionUnlocked ? .green : .orange)
                            Spacer()
                            if settingsStore.isEncryptionUnlocked {
                                Button(TGL10n.tr("settings.lock")) {
                                    Task { await settingsStore.lockEncryptionSession() }
                                }
                                .font(.caption.weight(.semibold))
                            } else {
                                Button(TGL10n.tr("settings.unlock")) {
                                    passwordError = nil
                                    showUnlockSheet = true
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }
                    }
                } header: {
                    Text(TGL10n.tr("settings.section_encryption"))
                } footer: {
                    Text(TGL10n.tr("settings.enc_footer"))
                }

                // 4. Media Library & Sync Section
                Section {
                    LabeledContent(TGL10n.tr("settings.photos_access"), value: photoLibrary.accessStatus.localizedTitle)
                    if photoLibrary.accessStatus == .limited {
                        Button(TGL10n.tr("settings.edit_limited_photos")) {
                            photoLibrary.presentLimitedLibraryPicker()
                        }
                    }
                    Button(TGL10n.tr("settings.open_ios_permissions")) {
                        photoLibrary.openSystemSettings()
                    }

                    Stepper(
                        TGL10n.tr("settings.parallel_uploads", Int64(settingsStore.maxConcurrentPhotoUploads)),
                        value: $settingsStore.maxConcurrentPhotoUploads,
                        in: 1...3
                    )
                } header: {
                    Text(TGL10n.tr("settings.section_photos"))
                } footer: {
                    Text(TGL10n.tr("settings.photos_footer"))
                }

                // 5. Appearance & Language (Native iOS Per-App Language via iOS Settings -> TGDrive -> Language)
                Section {
                    Picker(TGL10n.tr("settings.theme_picker"), selection: $settingsStore.themeMode) {
                        ForEach(AppThemeMode.allCases) { mode in
                            Text(mode.localizedTitle).tag(mode)
                        }
                    }

                    Button {
                        photoLibrary.openSystemSettings()
                    } label: {
                        HStack {
                            Label(TGL10n.tr("settings.language_row"), systemImage: "globe")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(TGL10n.currentLanguageDisplayName)
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.up.forward.app")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                } header: {
                    Text(TGL10n.tr("settings.section_appearance"))
                } footer: {
                    Text(TGL10n.tr("settings.language_footer"))
                }

                // 6. Maintenance & Recovery
                Section(TGL10n.tr("settings.section_maintenance")) {
                    LabeledContent(TGL10n.tr("settings.free_on_iphone"), value: ByteFormatting.string(from: settingsStore.availableDiskSpaceBytes))

                    Button(TGL10n.tr("settings.rebuild_db")) {
                        Task { await container.recoveryManager.rebuildDatabaseFromTelegramCloud() }
                    }

                    Button(TGL10n.tr("settings.clear_cache")) {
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
                    Button(TGL10n.tr("settings.sign_out_button"), role: .destructive) {
                        showSignOutAlert = true
                    }
                }
            }
            .navigationTitle(TGL10n.tr("settings.title"))
            .onAppear {
                workerDomainDraft = proxyManager.configuration.customWorkerDomain
                localPortDraft = String(proxyManager.configuration.localPort)
            }
            .alert(TGL10n.tr("settings.enc_warn_title"), isPresented: $showEncryptionWarning) {
                Button(TGL10n.tr("common.cancel"), role: .cancel) {}
                Button(TGL10n.tr("settings.enc_warn_confirm")) {
                    newPassword = ""
                    confirmPassword = ""
                    passwordError = nil
                    showSetPasswordSheet = true
                }
            } message: {
                Text(TGL10n.tr("settings.enc_warn_message"))
            }
            .alert(TGL10n.tr("settings.signout_title"), isPresented: $showSignOutAlert) {
                Button(TGL10n.tr("common.cancel"), role: .cancel) {}
                Button(TGL10n.tr("settings.signout_keep_api"), role: .destructive) {
                    Task { await container.handleSignOut(clearAPICredentials: false) }
                }
                Button(TGL10n.tr("settings.signout_clear_api"), role: .destructive) {
                    Task { await container.handleSignOut(clearAPICredentials: true) }
                }
            } message: {
                Text(TGL10n.tr("settings.signout_message"))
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
                Section(TGL10n.tr("settings.new_pwd_section")) {
                    SecureField(TGL10n.tr("settings.min_6_chars"), text: $newPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField(TGL10n.tr("settings.confirm_pwd"), text: $confirmPassword)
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
            .navigationTitle(TGL10n.tr("settings.set_pwd_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(TGL10n.tr("common.cancel")) { showSetPasswordSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(TGL10n.tr("settings.enable")) {
                        guard newPassword.count >= 6 else {
                            passwordError = TGL10n.tr("error.password_min_length")
                            return
                        }
                        guard newPassword == confirmPassword else {
                            passwordError = TGL10n.tr("error.passwords_do_not_match")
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
                Section(TGL10n.tr("settings.enter_pwd_section")) {
                    SecureField(TGL10n.tr("settings.pwd_placeholder"), text: $unlockPassword)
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
            .navigationTitle(TGL10n.tr("settings.unlock"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(TGL10n.tr("common.cancel")) { showUnlockSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(TGL10n.tr("settings.unlock")) {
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
