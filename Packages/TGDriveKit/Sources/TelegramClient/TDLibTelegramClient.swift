import Foundation
@preconcurrency import Network
import ProxyManager
import Security
import StorageManager
@preconcurrency import TDLibKit
import TGDriveModels
#if canImport(UIKit)
import UIKit
#endif

/// Thread-safe Sendable wrapper for TDLibClient (internally uses concurrent queryQueue + ConcurrentDictionary).
private final class TDClientBox: @unchecked Sendable {
    let raw: TDLibClient
    init(_ raw: TDLibClient) { self.raw = raw }
}

private final class TDManagerBox: @unchecked Sendable {
    let raw: TDLibClientManager
    init(_ raw: TDLibClientManager) { self.raw = raw }
}

private final class NWPathMonitorBox: @unchecked Sendable {
    let raw: NWPathMonitor
    init(_ raw: NWPathMonitor) { self.raw = raw }
}

/// Production Telegram MTProto client built directly on Telegram's official TDLib (1.8.71) via TDLibKit.
///
/// Enforces:
/// - Real user MTProto authentication (API ID + Hash, phone, verification code, 2FA SRP password).
/// - Strict fail-closed proxy routing via TGDrive's local `127.0.0.1` tg-ws-proxy when enabled.
/// - Server-confirmed lossless document uploads (`disableContentTypeDetection: true`).
/// - Automatic FloodWait parsing & network type synchronization via `NWPathMonitor`.
/// - Strictly isolated non-Sendable TDLibKit types inside `nonisolated` bridge helpers for Swift 6 safety.
public actor TDLibTelegramClient: TelegramClientProtocol {
    private static let tgdriveProxyComment = "TGDrive-Local-WS-Proxy"
    private static let standardMaxFileSizeBytes: Int64 = 2_000_000_000 // ~1.86 GiB standard Telegram limit
    private static let premiumMaxFileSizeBytes: Int64 = 4_000_000_000  // ~3.72 GiB Premium Telegram limit

    private let directoryManager: AccountDirectoryManager
    private let secretStore: SecureSecretStoring

    private var managerBox: TDManagerBox?
    private var clientBox: TDClientBox?
    private var activeCredentials: TelegramAPICredentials?
    private var activeAccountKey: String = "default"
    private var tdlibParametersSent = false

    private var currentProxyConfig = TGProxyConfiguration()
    private var currentProxyEndpoint: LocalTGWSProxyServer.EndpointInfo?
    private var activeProxyId: Int?

    private var cachedIsPremium: Bool = false
    private var cachedMaxFileSize: Int64?

    private var pathMonitorBox: NWPathMonitorBox?
    private let pathMonitorQueue = DispatchQueue(label: "com.tgdrive.tdlib.netmonitor")

    // Pending server delivery confirmations keyed by temporary local message ID
    private struct PendingSend {
        let localFilePath: String?
        let expectedSize: Int64
        let progress: (@Sendable (Int64, Int64) -> Void)?
        let continuation: CheckedContinuation<TelegramMessageRecord, Swift.Error>
    }
    private var pendingSends: [Int64: PendingSend] = [:]

    // Pending download continuations keyed by TDLib fileId
    private struct PendingDownload {
        let progress: (@Sendable (Int64, Int64) -> Void)?
        let continuation: CheckedContinuation<URL, Swift.Error>
    }
    private var pendingDownloads: [Int: [PendingDownload]] = [:]

    private let eventContinuation: AsyncStream<TelegramEvent>.Continuation
    public nonisolated let events: AsyncStream<TelegramEvent>

    private enum DecodedTDLibUpdate: Sendable {
        case authorization(TelegramAuthStep)
        case connection(TelegramConnectionStatus)
        case messageSendSucceeded(oldMessageId: Int64, message: TelegramMessageRecord)
        case messageSendFailed(oldMessageId: Int64, error: TGDriveError)
        case fileUpdated(TelegramFileInfo)
        case ignored
    }

    private enum SentMessageInitialResult: Sendable {
        case delivered(TelegramMessageRecord)
        case pending(tempMessageId: Int64)
        case failed(TGDriveError)
    }

    private enum LocalNetworkKind: Sendable {
        case none
        case wifi
        case mobile
        case other
    }

    public init(
        directoryManager: AccountDirectoryManager,
        secretStore: SecureSecretStoring
    ) {
        self.directoryManager = directoryManager
        self.secretStore = secretStore

        var captured: AsyncStream<TelegramEvent>.Continuation?
        self.events = AsyncStream { continuation in
            captured = continuation
        }
        self.eventContinuation = captured!
    }

    // MARK: - Session & Proxy Lifecycle

    public func startSession(
        credentials: TelegramAPICredentials,
        accountKey: String,
        proxyConfig: TGProxyConfiguration,
        proxyEndpoint: LocalTGWSProxyServer.EndpointInfo?
    ) async throws {
        guard credentials.apiId > 0, credentials.apiHash.count >= 16 else {
            throw TGDriveError.invalidAPICredentials
        }

        self.activeCredentials = credentials
        self.activeAccountKey = accountKey
        self.currentProxyConfig = proxyConfig
        self.currentProxyEndpoint = proxyEndpoint
        self.tdlibParametersSent = false

        // Fail-closed guard BEFORE opening any network socket to Telegram
        if proxyConfig.isEnabled && proxyEndpoint == nil {
            eventContinuation.yield(.connectionState(.proxyError("Локальный прокси не запущен")))
            throw TGDriveError.proxyRequiredButUnavailable("Локальный WS-прокси не запущен")
        }

        if managerBox == nil {
            managerBox = TDManagerBox(TDLibClientManager())
        }

        if let existing = clientBox {
            await Self.bridgeClose(existing)
            clientBox = nil
        }

        let created = managerBox!.raw.createClient { [weak self] data, _ in
            guard let self else { return }
            Task {
                await self.handleRawTDLibUpdate(data)
            }
        }
        let box = TDClientBox(created)
        self.clientBox = box

        // Minimize TDLib native stderr logging so no sensitive payload ever leaks to device logs
        await Self.bridgeSetLogVerbosity(box, level: 1)

        // Apply proxy BEFORE sending TDLib parameters so initial DC connection obeys proxy strictly
        try await applyProxyTransport(proxyConfig: proxyConfig, endpoint: proxyEndpoint)

        // Query current auth state to kick off initialization
        let step = try await Self.bridgeGetAuthStep(box)
        await handleAuthStep(step)

        startNetworkMonitor()
    }

    public func applyProxyTransport(
        proxyConfig: TGProxyConfiguration,
        endpoint: LocalTGWSProxyServer.EndpointInfo?
    ) async throws {
        self.currentProxyConfig = proxyConfig
        self.currentProxyEndpoint = endpoint

        guard let box = clientBox else {
            if proxyConfig.isEnabled && endpoint == nil {
                eventContinuation.yield(.connectionState(.proxyError("Прокси недоступен")))
                throw TGDriveError.proxyRequiredButUnavailable("Прокси включён, но сервер не запущен")
            }
            return
        }

        await Self.bridgeRemoveTGDriveProxies(box, comment: Self.tgdriveProxyComment)
        activeProxyId = nil

        if proxyConfig.isEnabled {
            guard let endpoint else {
                // FAIL-CLOSED: point TDLib at an unreachable reserved loopback port so it CANNOT silently bypass proxy!
                _ = try? await Self.bridgeAddAndEnableMTProtoProxy(
                    box,
                    host: "127.0.0.1",
                    port: 1,
                    secret: "00000000000000000000000000000000",
                    comment: Self.tgdriveProxyComment
                )
                eventContinuation.yield(.connectionState(.proxyError("Локальный прокси недоступен")))
                throw TGDriveError.proxyRequiredButUnavailable("Сервер 127.0.0.1 не отвечает")
            }

            let addedId = try await Self.bridgeAddAndEnableMTProtoProxy(
                box,
                host: endpoint.host,
                port: Int(endpoint.port),
                secret: endpoint.secretHex,
                comment: Self.tgdriveProxyComment
            )
            activeProxyId = addedId
            TGLog.info("TelegramClient", "Enabled local TGDrive MTProto proxy on 127.0.0.1:\(endpoint.port)")
        } else {
            await Self.bridgeDisableProxy(box)
            TGLog.info("TelegramClient", "Disabled proxy; using direct Telegram MTProto connection.")
        }
    }

    // MARK: - Authentication RPCs

    public func submitPhoneNumber(_ phoneNumber: String) async throws {
        try enforceProxyInvariant()
        let box = try requireClient()
        try await Self.bridgeSubmitPhone(box, phoneNumber: phoneNumber)
    }

    public func submitAuthenticationCode(_ code: String) async throws {
        try enforceProxyInvariant()
        let box = try requireClient()
        try await Self.bridgeSubmitCode(box, code: code)
    }

    public func resendAuthenticationCode() async throws {
        try enforceProxyInvariant()
        let box = try requireClient()
        try await Self.bridgeResendCode(box)
    }

    public func submitPassword(_ password: String) async throws {
        try enforceProxyInvariant()
        let box = try requireClient()
        try await Self.bridgeSubmitPassword(box, password: password)
    }

    public func logOut() async throws {
        guard let box = clientBox else { return }
        try await Self.bridgeLogOut(box)
    }

    public func closeClient() async {
        stopNetworkMonitor()
        failAllPendingOperations(with: TGDriveError.cancelled)
        if let box = clientBox {
            await Self.bridgeClose(box)
        }
        self.clientBox = nil
        self.tdlibParametersSent = false
        eventContinuation.yield(.connectionState(.disconnected))
    }

    // MARK: - Account & Dynamic Limits

    public func getCurrentUser() async throws -> TelegramAccountProfile {
        try enforceProxyInvariant()
        let box = try requireClient()
        let profile = try await Self.bridgeGetMe(box)
        cachedIsPremium = profile.isPremium
        return profile
    }

    public func effectiveMaxUploadFileSizeBytes() async -> Int64 {
        if let cachedMaxFileSize { return cachedMaxFileSize }
        guard let box = clientBox else { return Self.standardMaxFileSizeBytes }

        if let me = try? await Self.bridgeGetMe(box) {
            cachedIsPremium = me.isPremium
        }
        let accountBaseline = cachedIsPremium ? Self.premiumMaxFileSizeBytes : Self.standardMaxFileSizeBytes

        if let runtimeLimit = await Self.bridgeGetIntegerOption(box, name: "file_size_limit"), runtimeLimit > 0 {
            let resolved = min(accountBaseline, runtimeLimit)
            cachedMaxFileSize = resolved
            return resolved
        }

        cachedMaxFileSize = accountBaseline
        return accountBaseline
    }

    // MARK: - Chat & Channel Operations

    public func loadAllChatIds() async throws -> [Int64] {
        try enforceProxyInvariant()
        let box = try requireClient()
        return try await Self.bridgeLoadAllChatIds(box)
    }

    public func getChat(chatId: Int64) async throws -> TelegramChatSummary {
        try enforceProxyInvariant()
        let box = try requireClient()
        return try await Self.bridgeGetChat(box, chatId: chatId)
    }

    public func getSupergroup(supergroupId: Int64) async throws -> TelegramSupergroupInfo {
        try enforceProxyInvariant()
        let box = try requireClient()
        return try await Self.bridgeGetSupergroup(box, supergroupId: supergroupId)
    }

    public func createPrivateChannel(title: String, description: String) async throws -> TelegramChatSummary {
        try enforceProxyInvariant()
        let box = try requireClient()
        return try await Self.bridgeCreatePrivateChannel(box, title: title, description: description)
    }

    // MARK: - Messaging, Server-Confirmed Document Upload & Download

    public func sendTextMessage(chatId: Int64, text: String) async throws -> TelegramMessageRecord {
        try enforceProxyInvariant()
        let box = try requireClient()
        let initial = try await Self.bridgeSendTextMessage(box, chatId: chatId, text: text)
        return try await awaitMessageConfirmation(initial: initial, localPath: nil, expectedSize: 0, progress: nil)
    }

    public func sendDocument(
        chatId: Int64,
        localFileURL: URL,
        caption: String,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> TelegramUploadConfirmation {
        try enforceProxyInvariant()
        let box = try requireClient()

        let fileSize = try StreamingHasher.fileSize(at: localFileURL)
        let maxAllowed = await effectiveMaxUploadFileSizeBytes()
        guard fileSize <= maxAllowed else {
            throw TGDriveError.fileTooLargeForTelegram(fileSize: fileSize, maxAllowed: maxAllowed)
        }

        let initial = try await Self.bridgeSendDocumentMessage(
            box,
            chatId: chatId,
            localFilePath: localFileURL.path,
            caption: caption
        )

        let confirmed = try await awaitMessageConfirmation(
            initial: initial,
            localPath: localFileURL.path,
            expectedSize: fileSize,
            progress: progress
        )

        guard case .document(let doc) = confirmed.content,
              !doc.file.remoteUniqueId.isEmpty else {
            throw TGDriveError.uploadFailed("Telegram не вернул подтверждённый идентификатор документа")
        }

        return TelegramUploadConfirmation(
            messageId: confirmed.id,
            fileId: doc.file.fileId,
            remoteUniqueId: doc.file.remoteUniqueId,
            uploadedSize: doc.file.size > 0 ? doc.file.size : fileSize
        )
    }

    public func getChatHistory(chatId: Int64, fromMessageId: Int64, limit: Int) async throws -> [TelegramMessageRecord] {
        try enforceProxyInvariant()
        let box = try requireClient()
        return try await Self.bridgeGetChatHistory(box, chatId: chatId, fromMessageId: fromMessageId, limit: limit)
    }

    public func getMessage(chatId: Int64, messageId: Int64) async throws -> TelegramMessageRecord? {
        try enforceProxyInvariant()
        let box = try requireClient()
        return try await Self.bridgeGetMessage(box, chatId: chatId, messageId: messageId)
    }

    public func downloadDocument(
        chatId: Int64,
        messageId: Int64,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> URL {
        try enforceProxyInvariant()
        let box = try requireClient()

        guard let message = try await getMessage(chatId: chatId, messageId: messageId),
              case .document(let payload) = message.content else {
            throw TGDriveError.downloadFailed("Сообщение \(messageId) не содержит документ в канале TGDrive")
        }

        let fileInfo = payload.file
        if fileInfo.isDownloadingCompleted,
           !fileInfo.localPath.isEmpty,
           FileManager.default.fileExists(atPath: fileInfo.localPath) {
            progress?(fileInfo.size, fileInfo.size)
            return URL(fileURLWithPath: fileInfo.localPath)
        }

        let started = try await Self.bridgeDownloadFile(box, fileId: fileInfo.fileId)
        if started.isDownloadingCompleted,
           !started.localPath.isEmpty,
           FileManager.default.fileExists(atPath: started.localPath) {
            progress?(started.size, started.size)
            return URL(fileURLWithPath: started.localPath)
        }

        let targetFileId = fileInfo.fileId
        return try await withTaskCancellationHandler {
            try await self.registerDownloadWaiter(fileId: targetFileId, progress: progress)
        } onCancel: { [weak self] in
            guard let self else { return }
            Task {
                await self.cancelDownload(fileId: targetFileId)
            }
        }
    }

    public func deleteLocalTDLibFileCache(fileId: Int) async {
        guard let box = clientBox else { return }
        await Self.bridgeDeleteFile(box, fileId: fileId)
    }

    // MARK: - Internal Actor State Management

    private func registerDownloadWaiter(
        fileId: Int,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let waiter = PendingDownload(progress: progress, continuation: continuation)
            pendingDownloads[fileId, default: []].append(waiter)
        }
    }

    private func handleRawTDLibUpdate(_ data: Data) async {
        guard let box = clientBox else { return }
        let proxyBlocked = currentProxyConfig.isEnabled && currentProxyEndpoint == nil
        let decoded = Self.bridgeDecodeUpdate(box, data: data, proxyBlocked: proxyBlocked)

        switch decoded {
        case .authorization(let step):
            await handleAuthStep(step)

        case .connection(let status):
            eventContinuation.yield(.connectionState(status))

        case .messageSendSucceeded(let oldId, let record):
            if let pending = pendingSends.removeValue(forKey: oldId) {
                pending.continuation.resume(returning: record)
            }

        case .messageSendFailed(let oldId, let error):
            if let pending = pendingSends.removeValue(forKey: oldId) {
                pending.continuation.resume(throwing: error)
            }

        case .fileUpdated(let info):
            eventContinuation.yield(.fileUpdated(info))

            if !info.localPath.isEmpty && info.uploadedSize > 0 {
                for (_, send) in pendingSends where send.localFilePath == info.localPath {
                    let total = max(info.size, send.expectedSize)
                    send.progress?(info.uploadedSize, total)
                }
            }

            if let waiters = pendingDownloads[info.fileId], !waiters.isEmpty {
                let total = info.size > 0 ? info.size : info.expectedSize
                for waiter in waiters {
                    waiter.progress?(info.downloadedSize, total)
                }
                if info.isDownloadingCompleted && !info.localPath.isEmpty {
                    pendingDownloads.removeValue(forKey: info.fileId)
                    let localURL = URL(fileURLWithPath: info.localPath)
                    for waiter in waiters {
                        waiter.continuation.resume(returning: localURL)
                    }
                }
            }

        case .ignored:
            break
        }
    }

    private func handleAuthStep(_ step: TelegramAuthStep) async {
        eventContinuation.yield(.authorizationState(step))
        if step == .initializing {
            await sendTdlibParametersIfNeeded()
        }
    }

    private func sendTdlibParametersIfNeeded() async {
        guard !tdlibParametersSent, let box = clientBox, let creds = activeCredentials else { return }
        tdlibParametersSent = true

        do {
            let dbDir = try directoryManager.tdlibDatabaseDirectory(for: activeAccountKey)
            let filesDir = try directoryManager.tdlibFilesDirectory(for: activeAccountKey)
            let encryptionKey = try getOrCreateTDLibEncryptionKey(accountKey: activeAccountKey)

            let deviceModel = await MainActor.run { Self.currentDeviceModel() }
            let sysVersion = await MainActor.run { Self.currentSystemVersion() }
            let langCode = Locale.preferredLanguages.first?.prefix(2).description ?? "en"

            try await Self.bridgeSetTdlibParameters(
                box,
                apiId: creds.apiId,
                apiHash: creds.apiHash,
                databaseDirectory: dbDir.path,
                filesDirectory: filesDir.path,
                databaseEncryptionKey: encryptionKey,
                deviceModel: deviceModel,
                systemLanguageCode: langCode,
                systemVersion: sysVersion,
                useTestDc: currentProxyConfig.useTestDC
            )
        } catch {
            tdlibParametersSent = false
            TGLog.error("TelegramClient", "Failed to initialize TDLib parameters: \(error.localizedDescription)")
        }
    }

    private func awaitMessageConfirmation(
        initial: SentMessageInitialResult,
        localPath: String?,
        expectedSize: Int64,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> TelegramMessageRecord {
        switch initial {
        case .delivered(let record):
            return record
        case .failed(let error):
            throw error
        case .pending(let tempMessageId):
            return try await withCheckedThrowingContinuation { continuation in
                pendingSends[tempMessageId] = PendingSend(
                    localFilePath: localPath,
                    expectedSize: expectedSize,
                    progress: progress,
                    continuation: continuation
                )
            }
        }
    }

    private func cancelDownload(fileId: Int) async {
        if let waiters = pendingDownloads.removeValue(forKey: fileId) {
            for w in waiters {
                w.continuation.resume(throwing: TGDriveError.cancelled)
            }
        }
        if let box = clientBox {
            await Self.bridgeCancelDownload(box, fileId: fileId)
        }
    }

    private func failAllPendingOperations(with error: Swift.Error) {
        let sends = pendingSends
        pendingSends.removeAll()
        for (_, send) in sends {
            send.continuation.resume(throwing: error)
        }

        let downloads = pendingDownloads
        pendingDownloads.removeAll()
        for (_, list) in downloads {
            for item in list {
                item.continuation.resume(throwing: error)
            }
        }
    }

    // MARK: - Network Monitoring (Wi-Fi / Cellular / Offline)

    private func startNetworkMonitor() {
        stopNetworkMonitor()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let kind: LocalNetworkKind
            if path.status != .satisfied {
                kind = .none
            } else if path.usesInterfaceType(.wifi) {
                kind = .wifi
            } else if path.usesInterfaceType(.cellular) {
                kind = .mobile
            } else {
                kind = .other
            }
            Task {
                await self.updateTDLibNetworkType(kind)
            }
        }
        monitor.start(queue: pathMonitorQueue)
        self.pathMonitorBox = NWPathMonitorBox(monitor)
    }

    private func stopNetworkMonitor() {
        pathMonitorBox?.raw.cancel()
        pathMonitorBox = nil
    }

    private func updateTDLibNetworkType(_ kind: LocalNetworkKind) async {
        guard let box = clientBox else { return }
        await Self.bridgeSetNetworkType(box, kind: kind)
    }

    // MARK: - Guards & Keychain Key

    private func requireClient() throws -> TDClientBox {
        guard let box = clientBox else {
            throw TGDriveError.notAuthenticated
        }
        return box
    }

    private func enforceProxyInvariant() throws {
        if currentProxyConfig.isEnabled && currentProxyEndpoint == nil {
            throw TGDriveError.proxyRequiredButUnavailable("Прокси включён, но неактивен. Прямое подключение запрещено.")
        }
    }

    private func getOrCreateTDLibEncryptionKey(accountKey: String) throws -> Data {
        let keyName = KeychainKey.tdlibDatabaseKey(accountKey: accountKey)
        if let existing = try secretStore.getData(forKey: keyName), existing.count == 32 {
            return existing
        }
        var key = Data(count: 32)
        let rc = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard rc == errSecSuccess else {
            throw TGDriveError.encryptionFailed("Unable to generate TDLib database key")
        }
        try secretStore.setData(key, forKey: keyName)
        return key
    }

    // MARK: - Nonisolated TDLibKit Bridge Helpers (Zero non-Sendable types cross actor boundary)

    private nonisolated static func bridgeSetLogVerbosity(_ box: TDClientBox, level: Int) async {
        _ = try? await box.raw.setLogVerbosityLevel(newVerbosityLevel: level)
    }

    private nonisolated static func bridgeClose(_ box: TDClientBox) async {
        _ = try? await box.raw.close()
    }

    private nonisolated static func bridgeLogOut(_ box: TDClientBox) async throws {
        do {
            _ = try await box.raw.logOut()
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeGetAuthStep(_ box: TDClientBox) async throws -> TelegramAuthStep {
        do {
            let state = try await box.raw.getAuthorizationState()
            return mapAuthState(state)
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeRemoveTGDriveProxies(_ box: TDClientBox, comment: String) async {
        if let existing = try? await box.raw.getProxies() {
            for item in existing.proxies where item.comment == comment {
                _ = try? await box.raw.removeProxy(proxyId: item.id)
            }
        }
    }

    private nonisolated static func bridgeAddAndEnableMTProtoProxy(
        _ box: TDClientBox,
        host: String,
        port: Int,
        secret: String,
        comment: String
    ) async throws -> Int {
        do {
            let tdProxy = Proxy(
                port: port,
                server: host,
                type: .proxyTypeMtproto(ProxyTypeMtproto(secret: secret))
            )
            let added = try await box.raw.addProxy(comment: comment, enable: true, proxy: tdProxy)
            _ = try? await box.raw.enableProxy(proxyId: added.id)
            return added.id
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeDisableProxy(_ box: TDClientBox) async {
        _ = try? await box.raw.disableProxy()
    }

    private nonisolated static func bridgeSubmitPhone(_ box: TDClientBox, phoneNumber: String) async throws {
        do {
            _ = try await box.raw.setAuthenticationPhoneNumber(phoneNumber: phoneNumber, settings: nil)
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeSubmitCode(_ box: TDClientBox, code: String) async throws {
        do {
            _ = try await box.raw.checkAuthenticationCode(code: code)
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeResendCode(_ box: TDClientBox) async throws {
        do {
            _ = try await box.raw.resendAuthenticationCode(reason: nil)
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeSubmitPassword(_ box: TDClientBox, password: String) async throws {
        do {
            _ = try await box.raw.checkAuthenticationPassword(password: password)
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeSetTdlibParameters(
        _ box: TDClientBox,
        apiId: Int,
        apiHash: String,
        databaseDirectory: String,
        filesDirectory: String,
        databaseEncryptionKey: Data,
        deviceModel: String,
        systemLanguageCode: String,
        systemVersion: String,
        useTestDc: Bool
    ) async throws {
        do {
            _ = try await box.raw.setTdlibParameters(
                apiHash: apiHash,
                apiId: apiId,
                applicationVersion: "1.0.0",
                databaseDirectory: databaseDirectory,
                databaseEncryptionKey: databaseEncryptionKey,
                deviceModel: deviceModel,
                filesDirectory: filesDirectory,
                systemLanguageCode: systemLanguageCode,
                systemVersion: systemVersion,
                useChatInfoDatabase: true,
                useFileDatabase: true,
                useMessageDatabase: true,
                useSecretChats: false,
                useTestDc: useTestDc
            )
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeGetMe(_ box: TDClientBox) async throws -> TelegramAccountProfile {
        do {
            let user = try await box.raw.getMe()
            return TelegramAccountProfile(
                id: user.id,
                firstName: user.firstName,
                lastName: user.lastName,
                username: user.usernames?.activeUsernames.first,
                phoneNumber: user.phoneNumber,
                isPremium: user.isPremium
            )
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeGetIntegerOption(_ box: TDClientBox, name: String) async -> Int64? {
        guard let option = try? await box.raw.getOption(name: name),
              case .optionValueInteger(let intVal) = option else {
            return nil
        }
        return intVal.value.rawValue
    }

    private nonisolated static func bridgeLoadAllChatIds(_ box: TDClientBox) async throws -> [Int64] {
        for list in [ChatList.chatListMain, ChatList.chatListArchive] {
            var iterations = 0
            while iterations < 40 {
                iterations += 1
                do {
                    _ = try await box.raw.loadChats(chatList: list, limit: 100)
                } catch let tdErr as TDLibKit.Error where tdErr.code == 404 {
                    break
                } catch {
                    break
                }
            }
        }

        var uniqueIds: [Int64] = []
        var seen = Set<Int64>()
        for list in [ChatList.chatListMain, ChatList.chatListArchive] {
            if let chats = try? await box.raw.getChats(chatList: list, limit: 1000) {
                for id in chats.chatIds where seen.insert(id).inserted {
                    uniqueIds.append(id)
                }
            }
        }
        return uniqueIds
    }

    private nonisolated static func bridgeGetChat(_ box: TDClientBox, chatId: Int64) async throws -> TelegramChatSummary {
        do {
            let chat = try await box.raw.getChat(chatId: chatId)
            let supergroupId: Int64?
            let isChannel: Bool
            if case .chatTypeSupergroup(let sg) = chat.type {
                supergroupId = sg.supergroupId
                isChannel = sg.isChannel
            } else {
                supergroupId = nil
                isChannel = false
            }
            return TelegramChatSummary(
                id: chat.id,
                title: chat.title,
                supergroupId: supergroupId,
                isChannel: isChannel
            )
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeGetSupergroup(_ box: TDClientBox, supergroupId: Int64) async throws -> TelegramSupergroupInfo {
        do {
            let sg = try await box.raw.getSupergroup(supergroupId: supergroupId)
            let hasPublicUsername = !(sg.usernames?.activeUsernames.isEmpty ?? true)
            let isAdmin: Bool
            switch sg.status {
            case .chatMemberStatusCreator, .chatMemberStatusAdministrator:
                isAdmin = true
            default:
                isAdmin = false
            }
            return TelegramSupergroupInfo(
                id: sg.id,
                isChannel: sg.isChannel,
                isPrivate: !hasPublicUsername,
                isCreatorOrAdmin: isAdmin,
                createdDate: Date(timeIntervalSince1970: TimeInterval(sg.date))
            )
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeCreatePrivateChannel(
        _ box: TDClientBox,
        title: String,
        description: String
    ) async throws -> TelegramChatSummary {
        do {
            let chat = try await box.raw.createNewSupergroupChat(
                description: description,
                forImport: false,
                isChannel: true,
                isForum: false,
                location: nil,
                messageAutoDeleteTime: 0,
                title: title
            )
            let sgId: Int64?
            if case .chatTypeSupergroup(let sg) = chat.type {
                sgId = sg.supergroupId
            } else {
                sgId = nil
            }
            return TelegramChatSummary(
                id: chat.id,
                title: chat.title,
                supergroupId: sgId,
                isChannel: true
            )
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeSendTextMessage(
        _ box: TDClientBox,
        chatId: Int64,
        text: String
    ) async throws -> SentMessageInitialResult {
        do {
            let content = InputMessageContent.inputMessageText(
                InputMessageText(
                    clearDraft: true,
                    linkPreviewOptions: nil,
                    text: FormattedText(entities: [], text: text)
                )
            )
            let msg = try await box.raw.sendMessage(
                chatId: chatId,
                inputMessageContent: content,
                options: nil,
                replyMarkup: nil,
                replyTo: nil,
                topicId: nil
            )
            return mapInitialSend(msg)
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeSendDocumentMessage(
        _ box: TDClientBox,
        chatId: Int64,
        localFilePath: String,
        caption: String
    ) async throws -> SentMessageInitialResult {
        do {
            // CRITICAL: Always send as InputMessageDocument with disableContentTypeDetection = true
            // so Telegram NEVER applies photo/video compression or format conversion!
            let inputDoc = InputDocument(
                disableContentTypeDetection: true,
                document: .inputFileLocal(InputFileLocal(path: localFilePath)),
                thumbnail: nil
            )
            let content = InputMessageContent.inputMessageDocument(
                InputMessageDocument(
                    caption: caption.isEmpty ? nil : FormattedText(entities: [], text: caption),
                    document: inputDoc
                )
            )
            let msg = try await box.raw.sendMessage(
                chatId: chatId,
                inputMessageContent: content,
                options: nil,
                replyMarkup: nil,
                replyTo: nil,
                topicId: nil
            )
            return mapInitialSend(msg)
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeGetChatHistory(
        _ box: TDClientBox,
        chatId: Int64,
        fromMessageId: Int64,
        limit: Int
    ) async throws -> [TelegramMessageRecord] {
        do {
            let response = try await box.raw.getChatHistory(
                chatId: chatId,
                fromMessageId: fromMessageId,
                limit: limit,
                offset: 0,
                onlyLocal: false
            )
            return (response.messages ?? []).map(mapMessage)
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeGetMessage(
        _ box: TDClientBox,
        chatId: Int64,
        messageId: Int64
    ) async throws -> TelegramMessageRecord? {
        do {
            let msg = try await box.raw.getMessage(chatId: chatId, messageId: messageId)
            return mapMessage(msg)
        } catch let tdErr as TDLibKit.Error where tdErr.code == 404 {
            return nil
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeDownloadFile(_ box: TDClientBox, fileId: Int) async throws -> TelegramFileInfo {
        do {
            let file = try await box.raw.downloadFile(
                fileId: fileId,
                limit: 0,
                offset: 0,
                priority: 32,
                synchronous: false
            )
            return mapFile(file)
        } catch {
            throw mapError(error)
        }
    }

    private nonisolated static func bridgeCancelDownload(_ box: TDClientBox, fileId: Int) async {
        _ = try? await box.raw.cancelDownloadFile(fileId: fileId, onlyIfPending: false)
    }

    private nonisolated static func bridgeDeleteFile(_ box: TDClientBox, fileId: Int) async {
        _ = try? await box.raw.deleteFile(fileId: fileId)
    }

    private nonisolated static func bridgeSetNetworkType(_ box: TDClientBox, kind: LocalNetworkKind) async {
        let tdNetType: NetworkType
        switch kind {
        case .none: tdNetType = .networkTypeNone
        case .wifi: tdNetType = .networkTypeWiFi
        case .mobile: tdNetType = .networkTypeMobile
        case .other: tdNetType = .networkTypeOther
        }
        _ = try? await box.raw.setNetworkType(type: tdNetType)
    }

    private nonisolated static func bridgeDecodeUpdate(
        _ box: TDClientBox,
        data: Data,
        proxyBlocked: Bool
    ) -> DecodedTDLibUpdate {
        guard let update = try? box.raw.decoder.decode(Update.self, from: data) else {
            return .ignored
        }
        switch update {
        case .updateAuthorizationState(let authUpdate):
            return .authorization(mapAuthState(authUpdate.authorizationState))

        case .updateConnectionState(let connUpdate):
            return .connection(mapConnectionState(connUpdate.state, proxyBlocked: proxyBlocked))

        case .updateMessageSendSucceeded(let succeeded):
            return .messageSendSucceeded(
                oldMessageId: succeeded.oldMessageId,
                message: mapMessage(succeeded.message)
            )

        case .updateMessageSendFailed(let failed):
            return .messageSendFailed(
                oldMessageId: failed.oldMessageId,
                error: mapTDLibError(failed.error)
            )

        case .updateFile(let fileUpdate):
            return .fileUpdated(mapFile(fileUpdate.file))

        default:
            return .ignored
        }
    }

    // MARK: - Pure Mappers

    private nonisolated static func mapInitialSend(_ msg: Message) -> SentMessageInitialResult {
        if msg.sendingState == nil {
            return .delivered(mapMessage(msg))
        }
        if case .messageSendingStateFailed(let failed) = msg.sendingState {
            return .failed(mapTDLibError(failed.error))
        }
        return .pending(tempMessageId: msg.id)
    }

    private nonisolated static func mapAuthState(_ state: AuthorizationState) -> TelegramAuthStep {
        switch state {
        case .authorizationStateWaitTdlibParameters:
            return .initializing
        case .authorizationStateWaitPhoneNumber:
            return .waitPhoneNumber
        case .authorizationStateWaitCode(let waitCode):
            return .waitCode(
                phoneNumber: waitCode.codeInfo.phoneNumber,
                timeout: waitCode.codeInfo.timeout
            )
        case .authorizationStateWaitPassword(let waitPassword):
            return .waitPassword(hint: waitPassword.passwordHint)
        case .authorizationStateReady:
            return .ready
        case .authorizationStateLoggingOut:
            return .loggingOut
        case .authorizationStateClosing, .authorizationStateClosed:
            return .closed
        default:
            return .initializing
        }
    }

    private nonisolated static func mapError(_ error: Swift.Error) -> TGDriveError {
        if let tgErr = error as? TGDriveError { return tgErr }
        if let tdErr = error as? TDLibKit.Error { return mapTDLibError(tdErr) }
        return .telegramError(code: -1, message: error.localizedDescription)
    }

    private nonisolated static func mapTDLibError(_ err: TDLibKit.Error) -> TGDriveError {
        if err.code == 429 || err.message.localizedCaseInsensitiveContains("FLOOD_WAIT") || err.message.localizedCaseInsensitiveContains("retry after") {
            let digits = err.message
                .components(separatedBy: CharacterSet.decimalDigits.inverted)
                .compactMap(Int.init)
                .last ?? 30
            return .floodWait(seconds: max(1, digits))
        }
        return .telegramError(code: err.code, message: err.message)
    }

    private nonisolated static func mapConnectionState(_ state: ConnectionState, proxyBlocked: Bool) -> TelegramConnectionStatus {
        if proxyBlocked {
            return .proxyError("Локальный прокси недоступен")
        }
        switch state {
        case .connectionStateWaitingForNetwork: return .waitingForNetwork
        case .connectionStateConnectingToProxy: return .connectingToProxy
        case .connectionStateConnecting: return .connecting
        case .connectionStateUpdating: return .updating
        case .connectionStateReady: return .ready
        }
    }

    private nonisolated static func mapMessage(_ msg: Message) -> TelegramMessageRecord {
        let kind: TelegramMessageKind
        switch msg.content {
        case .messageText(let textMsg):
            kind = .text(textMsg.text.text)
        case .messageDocument(let docMsg):
            kind = .document(
                TelegramDocumentPayload(
                    fileName: docMsg.document.fileName,
                    mimeType: docMsg.document.mimeType,
                    caption: docMsg.caption.text,
                    file: mapFile(docMsg.document.document)
                )
            )
        default:
            kind = .other
        }
        return TelegramMessageRecord(
            id: msg.id,
            chatId: msg.chatId,
            date: Date(timeIntervalSince1970: TimeInterval(msg.date)),
            content: kind
        )
    }

    private nonisolated static func mapFile(_ file: File) -> TelegramFileInfo {
        TelegramFileInfo(
            fileId: file.id,
            size: file.size,
            expectedSize: file.expectedSize,
            localPath: file.local.path,
            isDownloadingActive: file.local.isDownloadingActive,
            isDownloadingCompleted: file.local.isDownloadingCompleted,
            downloadedSize: file.local.downloadedSize,
            remoteId: file.remote.id,
            remoteUniqueId: file.remote.uniqueId,
            isUploadingActive: file.remote.isUploadingActive,
            isUploadingCompleted: file.remote.isUploadingCompleted,
            uploadedSize: file.remote.uploadedSize
        )
    }

    @MainActor
    private static func currentDeviceModel() -> String {
        #if canImport(UIKit)
        return UIDevice.current.model
        #else
        return "iPhone"
        #endif
    }

    @MainActor
    private static func currentSystemVersion() -> String {
        #if canImport(UIKit)
        return "iOS \(UIDevice.current.systemVersion)"
        #else
        return "iOS 16.0"
        #endif
    }
}
