import Combine
import Foundation
import ProxyManager
import StorageManager
import TelegramClient
import TGDriveModels

/// Coordinates Telegram MTProto authentication, secure Keychain credential storage,
/// FloodWait handling, session restoration, and clean account sign-out.
@MainActor
public final class AuthenticationManager: ObservableObject {
    @Published public private(set) var authStep: TelegramAuthStep = .apiCredentials
    @Published public private(set) var connectionStatus: TelegramConnectionStatus = .disconnected
    @Published public private(set) var currentProfile: TelegramAccountProfile?
    @Published public private(set) var isBusy: Bool = false
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var floodWaitRemainingSeconds: Int = 0

    private let telegramClient: any TelegramClientProtocol
    private let secretStore: SecureSecretStoring
    private let directoryManager: AccountDirectoryManager
    private let proxyManager: ProxyManager

    private let eventsTaskBox = CancellableTaskBox()
    private let floodWaitTaskBox = CancellableTaskBox()
    private var currentSessionAccountKey: String

    public var onAuthenticated: (@MainActor (TelegramAccountProfile, String) async -> Void)?
    public var onSignedOut: (@MainActor () async -> Void)?

    public init(
        telegramClient: any TelegramClientProtocol,
        secretStore: SecureSecretStoring,
        directoryManager: AccountDirectoryManager,
        proxyManager: ProxyManager
    ) {
        self.telegramClient = telegramClient
        self.secretStore = secretStore
        self.directoryManager = directoryManager
        self.proxyManager = proxyManager
        self.currentSessionAccountKey = (try? secretStore.getString(forKey: KeychainKey.activeAccountId)) ?? "primary"

        startListeningToTelegramEvents()
    }

    deinit {
        eventsTaskBox.cancel()
        floodWaitTaskBox.cancel()
    }

    public var activeAccountKey: String {
        currentSessionAccountKey
    }

    /// Attempts to resume an existing Telegram MTProto session stored in Keychain + TDLib DB.
    public func restoreSessionIfAvailable() async {
        await proxyManager.bootstrapIfNeeded()

        guard let apiIdStr = try? secretStore.getString(forKey: KeychainKey.telegramApiId),
              let apiId = Int(apiIdStr),
              let apiHash = try? secretStore.getString(forKey: KeychainKey.telegramApiHash),
              !apiHash.isEmpty else {
            authStep = .apiCredentials
            return
        }

        let creds = TelegramAPICredentials(apiId: apiId, apiHash: apiHash)
        await startClient(credentials: creds)
    }

    /// Saves Telegram API ID and API Hash into iOS Keychain and initiates real MTProto connection.
    public func configureAPICredentials(apiIdText: String, apiHash: String) async {
        errorMessage = nil
        let trimmedId = apiIdText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHash = apiHash.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let apiId = Int(trimmedId), apiId > 0 else {
            errorMessage = "Введите корректный числовой Telegram API ID."
            return
        }
        guard trimmedHash.count == 32, trimmedHash.allSatisfy({ $0.isHexDigit }) else {
            errorMessage = "Telegram API Hash должен состоять из 32 шестнадцатеричных символов."
            return
        }

        do {
            try secretStore.setString(String(apiId), forKey: KeychainKey.telegramApiId)
            try secretStore.setString(trimmedHash, forKey: KeychainKey.telegramApiHash)
            let creds = TelegramAPICredentials(apiId: apiId, apiHash: trimmedHash)
            await startClient(credentials: creds)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func submitPhoneNumber(_ phone: String) async {
        errorMessage = nil
        let cleaned = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 7 else {
            errorMessage = "Введите номер телефона в международном формате (например, +79991234567)."
            return
        }
        isBusy = true
        defer { isBusy = false }

        do {
            _ = try await proxyManager.ensureTransportReady()
            try await telegramClient.submitPhoneNumber(cleaned)
        } catch {
            handleError(error)
        }
    }

    public func submitCode(_ code: String) async {
        errorMessage = nil
        let cleaned = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 4 else {
            errorMessage = "Введите код подтверждения, полученный в Telegram."
            return
        }
        isBusy = true
        defer { isBusy = false }

        do {
            _ = try await proxyManager.ensureTransportReady()
            try await telegramClient.submitAuthenticationCode(cleaned)
        } catch {
            handleError(error)
        }
    }

    public func resendCode() async {
        errorMessage = nil
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await proxyManager.ensureTransportReady()
            try await telegramClient.resendAuthenticationCode()
        } catch {
            handleError(error)
        }
    }

    public func submitTwoFactorPassword(_ password: String) async {
        errorMessage = nil
        guard !password.isEmpty else {
            errorMessage = "Введите пароль двухэтапной аутентификации Telegram."
            return
        }
        isBusy = true
        defer { isBusy = false }

        do {
            _ = try await proxyManager.ensureTransportReady()
            try await telegramClient.submitPassword(password)
        } catch {
            handleError(error)
        }
    }

    public func resetAPICredentials() async {
        errorMessage = nil
        isBusy = true
        defer { isBusy = false }
        await telegramClient.closeClient()
        try? secretStore.delete(forKey: KeychainKey.telegramApiId)
        try? secretStore.delete(forKey: KeychainKey.telegramApiHash)
        currentProfile = nil
        authStep = .apiCredentials
    }

    public func signOut(clearCredentials: Bool = false) async {
        errorMessage = nil
        isBusy = true
        defer { isBusy = false }

        do {
            try await telegramClient.logOut()
        } catch {
            TGLog.warning("Auth", "TDLib logOut returned error (continuing local cleanup): \(error.localizedDescription)")
        }

        await telegramClient.closeClient()
        directoryManager.purgeAccountTemporaryAndDownloadCaches(for: currentSessionAccountKey)
        directoryManager.wipeAccountDirectory(for: currentSessionAccountKey)
        try? secretStore.delete(forKey: KeychainKey.tdlibDatabaseKey(accountKey: currentSessionAccountKey))
        try? secretStore.delete(forKey: KeychainKey.activeAccountId)

        if clearCredentials {
            try? secretStore.delete(forKey: KeychainKey.telegramApiId)
            try? secretStore.delete(forKey: KeychainKey.telegramApiHash)
            authStep = .apiCredentials
        } else {
            // Prepare a fresh isolated account slot for the next sign-in
            let freshSlot = "session-\(UUID().uuidString.prefix(8))"
            currentSessionAccountKey = freshSlot
            try? secretStore.setString(freshSlot, forKey: KeychainKey.activeAccountId)
            authStep = .apiCredentials
            if let apiIdStr = try? secretStore.getString(forKey: KeychainKey.telegramApiId),
               let apiId = Int(apiIdStr),
               let apiHash = try? secretStore.getString(forKey: KeychainKey.telegramApiHash) {
                await startClient(credentials: TelegramAPICredentials(apiId: apiId, apiHash: apiHash))
            }
        }

        currentProfile = nil
        await onSignedOut?()
    }

    public func retryConnectionWithCurrentProxy() async {
        errorMessage = nil
        if proxyManager.isEnabled {
            await proxyManager.setEnabled(true)
        }
        guard let apiIdStr = try? secretStore.getString(forKey: KeychainKey.telegramApiId),
              let apiId = Int(apiIdStr),
              let apiHash = try? secretStore.getString(forKey: KeychainKey.telegramApiHash) else {
            return
        }
        await startClient(credentials: TelegramAPICredentials(apiId: apiId, apiHash: apiHash))
    }

    // MARK: - Private Helpers

    private func startClient(credentials: TelegramAPICredentials) async {
        isBusy = true
        authStep = .initializing
        errorMessage = nil
        defer { isBusy = false }

        do {
            let endpoint = try await proxyManager.ensureTransportReady()
            try await telegramClient.startSession(
                credentials: credentials,
                accountKey: currentSessionAccountKey,
                proxyConfig: proxyManager.configuration,
                proxyEndpoint: endpoint
            )
        } catch {
            handleError(error)
        }
    }

    private func startListeningToTelegramEvents() {
        eventsTaskBox.replace(with: Task { [weak self] in
            guard let self else { return }
            for await event in self.telegramClient.events {
                switch event {
                case .authorizationState(let step):
                    await self.handleAuthStepChanged(step)
                case .connectionState(let status):
                    self.connectionStatus = status
                case .fileUpdated:
                    break
                }
            }
        })
    }

    private func handleAuthStepChanged(_ step: TelegramAuthStep) async {
        self.authStep = step
        if step == .ready {
            do {
                let profile = try await telegramClient.getCurrentUser()
                self.currentProfile = profile
                let accountIdKey = "user_\(profile.id)"
                try? secretStore.setString(currentSessionAccountKey, forKey: KeychainKey.activeAccountId)
                await onAuthenticated?(profile, accountIdKey)
            } catch {
                handleError(error)
            }
        }
    }

    private func handleError(_ error: Swift.Error) {
        if let tgError = error as? TGDriveError {
            if case .floodWait(let seconds) = tgError {
                startFloodWaitCountdown(seconds: seconds)
            }
            errorMessage = tgError.localizedDescription
        } else {
            errorMessage = error.localizedDescription
        }
    }

    private func startFloodWaitCountdown(seconds: Int) {
        floodWaitRemainingSeconds = seconds
        floodWaitTaskBox.replace(with: Task { [weak self] in
            var remaining = seconds
            while remaining > 0 && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                remaining -= 1
                self?.floodWaitRemainingSeconds = remaining
            }
        })
    }
}
