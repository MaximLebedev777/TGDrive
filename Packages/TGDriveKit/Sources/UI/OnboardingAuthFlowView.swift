import Authentication
import CloudManager
import ProxyManager
import SwiftUI
import TGDriveModels
#if canImport(UIKit)
import UIKit
#endif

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
                                Text(TGL10n.tr("auth.flood_wait_countdown", Int64(authManager.floodWaitRemainingSeconds)))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.orange)
                            }
                            if proxyManager.isEnabled && !proxyManager.runtimeState.isRunning {
                                Button(TGL10n.tr("auth.restart_proxy")) {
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
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        #if canImport(UIKit)
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                        #endif
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "globe")
                            Text(TGL10n.currentLanguageCode.uppercased())
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .accessibilityLabel(TGL10n.tr("settings.language_row"))
                }
            }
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
                Text(TGL10n.tr("auth.initializing_title"))
                    .font(.headline)
                Text(TGL10n.tr("auth.initializing_subtitle"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(TGL10n.tr("auth.change_api_keys")) {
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
                Text(TGL10n.tr("auth.signing_out"))
                    .font(.headline)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)

        case .ready:
            ProgressView(TGL10n.tr("auth.signed_in"))
                .padding(.vertical, 24)
        }
    }

    // MARK: - Step 1: API ID & API Hash

    private var apiCredentialsCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(TGL10n.tr("auth.setup_title"))
                .font(.headline)

            Text(TGL10n.tr("auth.setup_subtitle"))
                .font(.footnote)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Text(TGL10n.tr("auth.api_id_label"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField(TGL10n.tr("auth.api_id_placeholder"), text: $apiIdText)
                    .keyboardType(.numberPad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .tertiarySystemGroupedBackground)))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TGL10n.tr("auth.api_hash_label"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                SecureField(TGL10n.tr("auth.api_hash_placeholder"), text: $apiHashText)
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
                    Text(TGL10n.tr("auth.continue"))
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
            Text(TGL10n.tr("auth.phone_title"))
                .font(.headline)

            Text(TGL10n.tr("auth.phone_subtitle"))
                .font(.footnote)
                .foregroundStyle(.secondary)

            TextField(TGL10n.tr("auth.phone_placeholder"), text: $phoneNumberText)
                .keyboardType(.phonePad)
                .textContentType(.telephoneNumber)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .tertiarySystemGroupedBackground)))

            Button {
                Task { await authManager.submitPhoneNumber(phoneNumberText) }
            } label: {
                HStack {
                    if authManager.isBusy { ProgressView().tint(.white) }
                    Text(TGL10n.tr("auth.send_code"))
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(authManager.isBusy || authManager.floodWaitRemainingSeconds > 0 || phoneNumberText.isEmpty)

            Button(TGL10n.tr("auth.change_api_keys")) {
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
            Text(TGL10n.tr("auth.code_title"))
                .font(.headline)

            Text(TGL10n.tr("auth.code_subtitle", phone))
                .font(.footnote)
                .foregroundStyle(.secondary)

            TextField(TGL10n.tr("auth.code_placeholder"), text: $verificationCodeText)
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
                    Text(TGL10n.tr("auth.verify_code"))
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(authManager.isBusy || verificationCodeText.count < 4)

            HStack {
                Button(TGL10n.tr("auth.resend_code")) {
                    Task { await authManager.resendCode() }
                }
                .font(.footnote)
                .disabled(authManager.isBusy)

                Spacer()

                if timeout > 0 {
                    Text(TGL10n.tr("auth.timeout_format", Int64(timeout)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Step 4: 2FA Password

    private func twoFactorPasswordCard(hint: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(TGL10n.tr("auth.2fa_title"))
                .font(.headline)

            Text(TGL10n.tr("auth.2fa_subtitle"))
                .font(.footnote)
                .foregroundStyle(.secondary)

            if !hint.isEmpty {
                Label(TGL10n.tr("auth.2fa_hint", hint), systemImage: "lightbulb")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            SecureField(TGL10n.tr("auth.2fa_placeholder"), text: $twoFactorPasswordText)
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
                    Text(TGL10n.tr("auth.sign_in"))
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
                            Text(TGL10n.tr("cloud.discovering_title"))
                                .font(.headline)
                            Text(TGL10n.tr("cloud.discovering_subtitle"))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .tgCardStyle()

                    case .creatingChannel:
                        VStack(spacing: 14) {
                            ProgressView().controlSize(.large)
                            Text(TGL10n.tr("cloud.creating_title"))
                                .font(.headline)
                            Text(TGL10n.tr("cloud.creating_subtitle"))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .tgCardStyle()

                    case .awaitingUserSelection(let candidates):
                        VStack(alignment: .leading, spacing: 14) {
                            Text(TGL10n.tr("cloud.multiple_title"))
                                .font(.headline)
                            Text(TGL10n.tr("cloud.multiple_subtitle"))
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
                                            Text(TGL10n.tr("cloud.created_at", candidate.createdAt.formatted(date: .abbreviated, time: .shortened)))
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
                            Text(TGL10n.tr("cloud.failed_title"))
                                .font(.headline)
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button(TGL10n.tr("cloud.retry_discovery")) {
                                Task { await cloudManager.ensureCloudReady() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity)
                        .tgCardStyle()

                    case .ready:
                        EmptyView()
                    }

                    Button(TGL10n.tr("cloud.sign_out"), role: .destructive, action: onSignOut)
                        .font(.footnote)
                        .padding(.top, 8)
                }
                .padding(.horizontal, 20)
            }
            .background(Color(uiColor: .systemGroupedBackground))
        }
    }
}
