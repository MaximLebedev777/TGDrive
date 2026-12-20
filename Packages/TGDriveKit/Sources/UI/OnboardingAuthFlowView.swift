import Authentication
import CloudManager
import ProxyManager
import SwiftUI
import TGDriveModels

/// Handles First-Launch API ID / API Hash setup, Phone Number, Telegram Code, and 2FA Password.
/// Keeps the "Включить прокси" switch permanently visible on every single step.
public struct OnboardingAuthFlowView: View {
    @ObservedObject private var authManager: AuthenticationManager
    @ObservedObject private var proxyManager: ProxyManager

    @State private var apiIdText: String = ""
    @State private var apiHashText: String = ""
    @State private var phoneNumberText: String = ""
    @State private var verificationCodeText: String = ""
    @State private var twoFactorPasswordText: String = ""

    public init(authManager: AuthenticationManager, proxyManager: ProxyManager) {
        self.authManager = authManager
        self.proxyManager = proxyManager
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    // Brand header
                    VStack(spacing: 10) {
                        TGDriveLogoView(size: 68)
                        Text("TGDrive")
                            .font(.system(size: 32, weight: .bold, design: .rounded))
                        Text("Your personal cloud, powered by Telegram.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 16)

                    // Persistent local proxy switch (always visible during API setup & Telegram auth)
                    PersistentProxyToggleBar(proxyManager: proxyManager)

                    // Connection indicator when TDLib is active
                    if authManager.authStep != .apiCredentials {
                        ConnectionStatusBadge(status: authManager.connectionStatus)
                    }

                    // Active Auth Step Card
                    stepContent
                        .tgCardStyle()

                    // Error & FloodWait banner
                    if let error = authManager.errorMessage {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.red)
                                Text(error)
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                            }
                            if authManager.floodWaitRemainingSeconds > 0 {
                                Text("Ожидание FloodWait: \(authManager.floodWaitRemainingSeconds) сек.")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.orange)
                            }
                            if proxyManager.isEnabled && !proxyManager.runtimeState.isRunning {
                                Button("Перезапустить локальный прокси") {
                                    Task { await authManager.retryConnectionWithCurrentProxy() }
                                }
                                .font(.footnote.weight(.semibold))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.red.opacity(0.1))
                        )
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder
    private var stepContent: some View {
        switch authManager.authStep {
        case .apiCredentials, .closed:
            apiCredentialsCard

        case .initializing:
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                Text("Инициализация MTProto-сессии…")
                    .font(.headline)
                Text("Подключаемся к серверам Telegram через TDLib.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Изменить API ID / API Hash") {
                    Task { await authManager.resetAPICredentials() }
                }
                .font(.footnote)
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)

        case .waitPhoneNumber:
            phoneNumberCard

        case .waitCode(let phone, let timeout):
            verificationCodeCard(phone: phone, timeout: timeout)

        case .waitPassword(let hint):
            twoFactorPasswordCard(hint: hint)

        case .loggingOut:
            VStack(spacing: 14) {
                ProgressView()
                Text("Завершение сессии Telegram…")
                    .font(.headline)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)

        case .ready:
            ProgressView("Вход выполнен…")
                .padding(.vertical, 24)
        }
    }

    // MARK: - Step 1: API ID & API Hash

    private var apiCredentialsCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Настройка подключения Telegram")
                .font(.headline)

            Text("Введите ваши Telegram API ID и API Hash с портала my.telegram.org. API Hash сохраняется только в защищённом Keychain iOS.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Text("Telegram API ID")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("Например, 12345678", text: $apiIdText)
                    .keyboardType(.numberPad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .tertiarySystemGroupedBackground)))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Telegram API Hash")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                SecureField("32-символьный hex hash", text: $apiHashText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .tertiarySystemGroupedBackground)))
            }

            Button {
                Task {
                    await authManager.configureAPICredentials(apiIdText: apiIdText, apiHash: apiHashText)
                }
            } label: {
                HStack {
                    if authManager.isBusy {
                        ProgressView().tint(.white)
                    }
                    Text("Продолжить")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(authManager.isBusy || apiIdText.isEmpty || apiHashText.isEmpty)
        }
    }

    // MARK: - Step 2: Phone Number

    private var phoneNumberCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Вход в аккаунт Telegram")
                .font(.headline)

            Text("Укажите номер телефона в международном формате. Используется нативная пользовательская авторизация MTProto.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            TextField("+7 999 123 45 67", text: $phoneNumberText)
                .keyboardType(.phonePad)
                .textContentType(.telephoneNumber)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .tertiarySystemGroupedBackground)))

            Button {
                Task { await authManager.submitPhoneNumber(phoneNumberText) }
            } label: {
                HStack {
                    if authManager.isBusy { ProgressView().tint(.white) }
                    Text("Получить код подтверждения")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(authManager.isBusy || authManager.floodWaitRemainingSeconds > 0 || phoneNumberText.isEmpty)

            Button("Изменить API ID / API Hash") {
                Task { await authManager.resetAPICredentials() }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Step 3: Verification Code

    private func verificationCodeCard(phone: String, timeout: Int) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Код подтверждения")
                .font(.headline)

            Text("Telegram отправил код для номера \(phone). Код не сохраняется на устройстве.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            TextField("Код из Telegram", text: $verificationCodeText)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.title3.monospacedDigit())
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .tertiarySystemGroupedBackground)))

            Button {
                let code = verificationCodeText
                verificationCodeText = ""
                Task { await authManager.submitCode(code) }
            } label: {
                HStack {
                    if authManager.isBusy { ProgressView().tint(.white) }
                    Text("Подтвердить код")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(authManager.isBusy || verificationCodeText.count < 4)

            HStack {
                Button("Отправить код повторно") {
                    Task { await authManager.resendCode() }
                }
                .font(.footnote)
                .disabled(authManager.isBusy)

                Spacer()

                if timeout > 0 {
                    Text("Таймаут: \(timeout)с")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Step 4: 2FA Password

    private func twoFactorPasswordCard(hint: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Двухэтапная аутентификация")
                .font(.headline)

            Text("Ваш аккаунт защищён облачным паролем Telegram. Пароль передаётся по SRP MTProto и нигде не сохраняется.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if !hint.isEmpty {
                Label("Подсказка: \(hint)", systemImage: "lightbulb")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            SecureField("Облачный пароль Telegram", text: $twoFactorPasswordText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .tertiarySystemGroupedBackground)))

            Button {
                let pwd = twoFactorPasswordText
                twoFactorPasswordText = ""
                Task { await authManager.submitTwoFactorPassword(pwd) }
            } label: {
                HStack {
                    if authManager.isBusy { ProgressView().tint(.white) }
                    Text("Войти")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(authManager.isBusy || twoFactorPasswordText.isEmpty)
        }
    }
}

// MARK: - Cloud Discovery / Selection Screen

public struct CloudSetupFlowView: View {
    @ObservedObject private var cloudManager: CloudManager
    @ObservedObject private var proxyManager: ProxyManager
    private let onSignOut: () -> Void

    public init(
        cloudManager: CloudManager,
        proxyManager: ProxyManager,
        onSignOut: @escaping () -> Void
    ) {
        self.cloudManager = cloudManager
        self.proxyManager = proxyManager
        self.onSignOut = onSignOut
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    TGDriveLogoView(size: 64)
                        .padding(.top, 20)

                    PersistentProxyToggleBar(proxyManager: proxyManager)

                    switch cloudManager.setupState {
                    case .idle, .discovering:
                        VStack(spacing: 14) {
                            ProgressView().controlSize(.large)
                            Text("Поиск вашего облака TGDrive…")
                                .font(.headline)
                            Text("Проверяем существующие приватные каналы TGDrive и служебный маркер, чтобы восстановить облако без создания дубликатов.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .tgCardStyle()

                    case .creatingChannel:
                        VStack(spacing: 14) {
                            ProgressView().controlSize(.large)
                            Text("Создание приватного канала TGDrive…")
                                .font(.headline)
                            Text("Создаём ваш персональный приватный канал и записываем уникальный TGDrive UUID.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .tgCardStyle()

                    case .awaitingUserSelection(let candidates):
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Найдено несколько облаков TGDrive")
                                .font(.headline)
                            Text("Выберите приватный канал, к которому нужно подключиться. Дубликаты создаваться не будут.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)

                            ForEach(candidates) { candidate in
                                Button {
                                    Task { await cloudManager.selectCandidate(candidate) }
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(candidate.title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Text("UUID: \(candidate.cloudUUID.prefix(18))…")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                            Text("Создан: \(candidate.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(12)
                                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .tertiarySystemGroupedBackground)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .tgCardStyle()

                    case .failed(let message):
                        VStack(spacing: 14) {
                            Image(systemName: "exclamationmark.icloud.fill")
                                .font(.system(size: 40))
                                .foregroundStyle(.red)
                            Text("Не удалось подключить облако")
                                .font(.headline)
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("Повторить поиск") {
                                Task { await cloudManager.ensureCloudReady() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity)
                        .tgCardStyle()

                    case .ready:
                        EmptyView()
                    }

                    Button("Выйти из аккаунта", role: .destructive, action: onSignOut)
                        .font(.footnote)
                        .padding(.top, 8)
                }
                .padding(.horizontal, 20)
            }
            .background(Color(uiColor: .systemGroupedBackground))
        }
    }
}
