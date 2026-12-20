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

/// Production Telegram MTProto client built directly on Telegram's official TDLib (1.8.71) via TDLibKit.
///
/// Enforces:
/// - Real user MTProto authentication (API ID + Hash, phone, verification code, 2FA SRP password).
/// - Strict fail-closed proxy routing via TGDrive's local `127.0.0.1` tg-ws-proxy when enabled.
/// - Server-confirmed lossless document uploads (`disableContentTypeDetection: true`).
/// - Automatic FloodWait parsing & network type synchronization via `NWPathMonitor`.
public actor TDLibTelegramClient: TelegramClientProtocol {
    private static let tgdriveProxyComment = "TGDrive-Local-WS-Proxy"
    private static let standardMaxFileSizeBytes: Int64 = 2_000_000_000 // ~1.86 GiB standard Telegram limit
    private static let premiumMaxFileSizeBytes: Int64 = 4_000_000_000  // ~3.72 GiB Premium Telegram limit

    private let directoryManager: AccountDirectoryManager
    private let secretStore: SecureSecretStoring

    private var manager: TDLibClientManager?
    private var client: TDLibClient?
    private var activeCredentials: TelegramAPICredentials?
    private var activeAccountKey: String = "default"
    private var tdlibParametersSent = false

    private var currentProxyConfig = ProxyConfiguration()
    private var currentProxyEndpoint: LocalTGWSProxyServer.EndpointInfo?
    private var activeProxyId: Int?

    private var cachedIsPremium: Bool = false
    private var cachedMaxFileSize: Int64?

    private var pathMonitor: NWPathMonitor?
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
        proxyConfig: ProxyConfiguration,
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

        if manager == nil {
            manager = TDLibClientManager()
        }

        if let existingClient = client {
            try? await existingClient.close()
            client = nil
        }

        let createdClient = manager!.createClient { [weak self] data, _ in
            guard let self else { return }
            Task {
                await self.handleRawTDLibUpdate(data)
            }
        }
        self.client = createdClient

        // Minimize TDLib native stderr logging so no sensitive payload ever leaks to device logs
        _ = try? await createdClient.setLogVerbosityLevel(newVerbosityLevel: 1)

        // Apply proxy BEFORE sending TDLib parameters so initial DC connection obeys proxy strictly
        try await applyProxyTransport(proxyConfig: proxyConfig, endpoint: proxyEndpoint)

        // Query current auth state to kick off initialization
        let state = try await createdClient.getAuthorizationState()
        await handleAuthorizationState(state)

        startNetworkMonitor()
    }

    public func applyProxyTransport(
        proxyConfig: ProxyConfiguration,
        endpoint: LocalTGWSProxyServer.EndpointInfo?
    ) async throws {
        self.currentProxyConfig = proxyConfig
        self.currentProxyEndpoint = endpoint

        guard let client else {
            if proxyConfig.isEnabled && endpoint == nil {
                eventContinuation.yield(.connectionState(.proxyError("Прокси недоступен")))
                throw TGDriveError.proxyRequiredButUnavailable("Прокси включён, но сервер не запущен")
            }
            return
        }

        // Remove any previously registered TGDrive loopback proxies to keep TDLib proxy list clean
        if let existing = try? await client.getProxies() {
            for item in existing.proxies where item.comment == Self.tgdriveProxyComment {
                _ = try? await client.removeProxy(proxyId: item.id)
            }
        }
        activeProxyId = nil

        if proxyConfig.isEnabled {
            guard let endpoint else {
                // FAIL-CLOSED: point TDLib at an unreachable reserved loopback port so it CANNOT silently bypass proxy!
                let blockProxy = Proxy(
                    port: 1,
                    server: "127.0.0.1",
                    type: .proxyTypeMtproto(ProxyTypeMtproto(secret: "00000000000000000000000000000000"))
                )
                _ = try? await client.addProxy(
                    comment: Self.tgdriveProxyComment,
                    enable: true,
                    proxy: blockProxy
                )
                eventContinuation.yield(.connectionState(.proxyError("Локальный прокси недоступен")))
                throw TGDriveError.proxyRequiredButUnavailable("Сервер 127.0.0.1 не отвечает")
            }

            let tdProxy = Proxy(
                port: Int(endpoint.port),
                server: endpoint.host,
                type: .proxyTypeMtproto(ProxyTypeMtproto(secret: endpoint.secretHex))
            )
            let added = try await mapTDLibCall {
                try await client.addProxy(
                    comment: Self.tgdriveProxyComment,
                    enable: true,
                    proxy: tdProxy
                )
            }
            activeProxyId = added.id
            _ = try? await client.enableProxy(proxyId: added.id)
            TGLog.info("TelegramClient", "Enabled local TGDrive MTProto proxy on 127.0.0.1:\(endpoint.port)")
        } else {
            _ = try? await client.disableProxy()
            TGLog.info("TelegramClient", "Disabled proxy; using direct Telegram MTProto connection.")
        }
    }

    // MARK: - Authentication RPCs

    public func submitPhoneNumber(_ phoneNumber: String) async throws {
        try enforceProxyInvariant()
        let client = try requireClient()
        _ = try await mapTDLibCall {
            try await client.setAuthenticationPhoneNumber(
                phoneNumber: phoneNumber,
                settings: nil
            )
        }
    }

    public func submitAuthenticationCode(_ code: String) async throws {
        try enforceProxyInvariant()
        let client = try requireClient()
        _ = try await mapTDLibCall {
            try await client.checkAuthenticationCode(code: code)
        }
    }

    public func resendAuthenticationCode() async throws {
        try enforceProxyInvariant()
        let client = try requireClient()
        _ = try await mapTDLibCall {
            try await client.resendAuthenticationCode(reason: nil)
        }
    }

    public func submitPassword(_ password: String) async throws {
        try enforceProxyInvariant()
        let client = try requireClient()
        _ = try await mapTDLibCall {
            try await client.checkAuthenticationPassword(password: password)
        }
    }

    public func logOut() async throws {
        guard let client else { return }
        _ = try await mapTDLibCall {
            try await client.logOut()
        }
    }

    public func closeClient() async {
        stopNetworkMonitor()
        failAllPendingOperations(with: TGDriveError.cancelled)
        if let client {
            _ = try? await client.close()
        }
        self.client = nil
        self.tdlibParametersSent = false
        eventContinuation.yield(.connectionState(.disconnected))
    }

    // MARK: - Account & Dynamic Limits

    public func getCurrentUser() async throws -> TelegramAccountProfile {
        try enforceProxyInvariant()
        let client = try requireClient()
        let user = try await mapTDLibCall {
            try await client.getMe()
        }
        cachedIsPremium = user.isPremium
        return TelegramAccountProfile(
            id: user.id,
            firstName: user.firstName,
            lastName: user.lastName,
            username: user.usernames?.activeUsernames.first,
            phoneNumber: user.phoneNumber,
            isPremium: user.isPremium
        )
    }

    public func effectiveMaxUploadFileSizeBytes() async -> Int64 {
        if let cachedMaxFileSize { return cachedMaxFileSize }
        guard let client else { return Self.standardMaxFileSizeBytes }

        // Query live premium status + TDLib runtime option if exposed
        if let me = try? await client.getMe() {
            cachedIsPremium = me.isPremium
        }
        let accountBaseline = cachedIsPremium ? Self.premiumMaxFileSizeBytes : Self.standardMaxFileSizeBytes

        if let option = try? await client.getOption(name: "file_size_limit"),
           case .optionValueInteger(let intVal) = option,
           intVal.value.rawValue > 0 {
            let resolved = min(accountBaseline, intVal.value.rawValue)
            cachedMaxFileSize = resolved
            return resolved
        }

        cachedMaxFileSize = accountBaseline
        return accountBaseline
    }

    // MARK: - Chat & Channel Operations

    public func loadAllChatIds() async throws -> [Int64] {
        try enforceProxyInvariant()
        let client = try requireClient()

        // Exhaust both main and archived chat lists so relocated TGDrive channels are still discovered
        for list in [ChatList.chatListMain, ChatList.chatListArchive] {
            var iterations = 0
            while iterations < 40 {
                iterations += 1
                do {
                    _ = try await client.loadChats(chatList: list, limit: 100)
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
            if let chats = try? await client.getChats(chatList: list, limit: 1000) {
                for id in chats.chatIds where seen.insert(id).inserted {
                    uniqueIds.append(id)
                }
            }
        }
        return uniqueIds
    }

    public func getChat(chatId: Int64) async throws -> TelegramChatSummary {
        try enforceProxyInvariant()
        let client = try requireClient()
        let chat = try await mapTDLibCall {
            try await client.getChat(chatId: chatId)
        }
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
    }

    public func getSupergroup(supergroupId: Int64) async throws -> TelegramSupergroupInfo {
        try enforceProxyInvariant()
        let client = try requireClient()
        let sg = try await mapTDLibCall {
            try await client.getSupergroup(supergroupId: supergroupId)
        }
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
    }

    public func createPrivateChannel(title: String, description: String) async throws -> TelegramChatSummary {
        try enforceProxyInvariant()
        let client = try requireClient()
        let chat = try await mapTDLibCall {
            try await client.createNewSupergroupChat(
                description: description,
                forImport: false,
                isChannel: true,
                isForum: false,
                location: nil,
                messageAutoDeleteTime: 0,
                title: title
            )
        }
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
    }

    // MARK: - Messaging, Server-Confirmed Document Upload & Download

    public func sendTextMessage(chatId: Int64, text: String) async throws -> TelegramMessageRecord {
        try enforceProxyInvariant()
        let client = try requireClient()
        let content = InputMessageContent.inputMessageText(
            InputMessageText(
                clearDraft: true,
                linkPreviewOptions: nil,
                text: FormattedText(entities: [], text: text)
            )
        )
        let pending = try await mapTDLibCall {
            try await client.sendMessage(
                chatId: chatId,
                inputMessageContent: content,
                options: nil,
                replyMarkup: nil,
                replyTo: nil,
                topicId: nil
            )
        }
        return try await awaitMessageConfirmation(initialMessage: pending, localPath: nil, expectedSize: 0, progress: nil)
    }

    public func sendDocument(
        chatId: Int64,
        localFileURL: URL,
        caption: String,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> TelegramUploadConfirmation {
        try enforceProxyInvariant()
        let client = try requireClient()

        let fileSize = try StreamingHasher.fileSize(at: localFileURL)
        let maxAllowed = await effectiveMaxUploadFileSizeBytes()
        guard fileSize <= maxAllowed else {
            throw TGDriveError.fileTooLargeForTelegram(fileSize: fileSize, maxAllowed: maxAllowed)
        }

        // CRITICAL: Always send as InputMessageDocument with disableContentTypeDetection = true
        // so Telegram NEVER applies photo/video compression or format conversion!
        let inputDoc = InputDocument(
            disableContentTypeDetection: true,
            document: .inputFileLocal(InputFileLocal(path: localFileURL.path)),
            thumbnail: nil
        )
        let content = InputMessageContent.inputMessageDocument(
            InputMessageDocument(
                caption: caption.isEmpty ? nil : FormattedText(entities: [], text: caption),
                document: inputDoc
            )
        )

        let pendingMessage = try await mapTDLibCall {
            try await client.sendMessage(
                chatId: chatId,
                inputMessageContent: content,
                options: nil,
                replyMarkup: nil,
                replyTo: nil,
                topicId: nil
            )
        }

        let confirmed = try await awaitMessageConfirmation(
            initialMessage: pendingMessage,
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
        let client = try requireClient()
        let response = try await mapTDLibCall {
            try await client.getChatHistory(
                chatId: chatId,
                fromMessageId: fromMessageId,
                limit: limit,
                offset: 0,
                onlyLocal: false
            )
        }
        return (response.messages ?? []).map(Self.mapMessage)
    }

    public func getMessage(chatId: Int64, messageId: Int64) async throws -> TelegramMessageRecord? {
        try enforceProxyInvariant()
        let client = try requireClient()
        do {
            let msg = try await client.getMessage(chatId: chatId, messageId: messageId)
            return Self.mapMessage(msg)
        } catch let tdErr as TDLibKit.Error where tdErr.code == 404 {
            return nil
        } catch {
            throw mapError(error)
        }
    }

    public func downloadDocument(
        chatId: Int64,
        messageId: Int64,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> URL {
        try enforceProxyInvariant()
        let client = try requireClient()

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

        let started = try await mapTDLibCall {
            try await client.downloadFile(
                fileId: fileInfo.fileId,
                limit: 0,
                offset: 0,
                priority: 32,
                synchronous: false
            )
        }

        if started.local.isDownloadingCompleted,
           !started.local.path.isEmpty,
           FileManager.default.fileExists(atPath: started.local.path) {
            progress?(started.size, started.size)
            return URL(fileURLWithPath: started.local.path)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = PendingDownload(progress: progress, continuation: continuation)
                pendingDownloads[fileInfo.fileId, default: []].append(waiter)
            }
        } onCancel: { [weak self] in
            Task {
                await self?.cancelDownload(fileId: fileInfo.fileId)
            }
        }
    }

    public func deleteLocalTDLibFileCache(fileId: Int) async {
        guard let client else { return }
        _ = try? await client.deleteFile(fileId: fileId)
    }

    // MARK: - Internal Update Handling

    private func handleRawTDLibUpdate(_ data: Data) async {
        guard let client else { return }
        guard let update = try? client.decoder.decode(Update.self, from: data) else {
            return
        }

        switch update {
        case .updateAuthorizationState(let authUpdate):
            await handleAuthorizationState(authUpdate.authorizationState)

        case .updateConnectionState(let connUpdate):
            let mapped = mapConnectionState(connUpdate.state)
            eventContinuation.yield(.connectionState(mapped))

        case .updateMessageSendSucceeded(let succeeded):
            if let pending = pendingSends.removeValue(forKey: succeeded.oldMessageId) {
                let record = Self.mapMessage(succeeded.message)
                pending.continuation.resume(returning: record)
            }

        case .updateMessageSendFailed(let failed):
            if let pending = pendingSends.removeValue(forKey: failed.oldMessageId) {
                pending.continuation.resume(throwing: mapTDLibError(failed.error))
            }

        case .updateFile(let fileUpdate):
            let info = Self.mapFile(fileUpdate.file)
            eventContinuation.yield(.fileUpdated(info))

            // Notify upload progress watchers matching local file path
            if !info.localPath.isEmpty && info.uploadedSize > 0 {
                for (_, send) in pendingSends where send.localFilePath == info.localPath {
                    let total = max(info.size, send.expectedSize)
                    send.progress?(info.uploadedSize, total)
                }
            }

            // Notify download progress / completion watchers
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
                } else if !info.isDownloadingActive && !info.isDownloadingCompleted && info.downloadedSize == 0 {
                    // Check whether download was cancelled externally
                }
            }

        default:
            break
        }
    }

    private func handleAuthorizationState(_ state: AuthorizationState) async {
        switch state {
        case .authorizationStateWaitTdlibParameters:
            eventContinuation.yield(.authorizationState(.initializing))
            await sendTdlibParametersIfNeeded()

        case .authorizationStateWaitPhoneNumber:
            eventContinuation.yield(.authorizationState(.waitPhoneNumber))

        case .authorizationStateWaitCode(let waitCode):
            eventContinuation.yield(.authorizationState(
                .waitCode(
                    phoneNumber: waitCode.codeInfo.phoneNumber,
                    timeout: waitCode.codeInfo.timeout
                )
            ))

        case .authorizationStateWaitPassword(let waitPassword):
            eventContinuation.yield(.authorizationState(.waitPassword(hint: waitPassword.passwordHint)))

        case .authorizationStateReady:
            eventContinuation.yield(.authorizationState(.ready))

        case .authorizationStateLoggingOut:
            eventContinuation.yield(.authorizationState(.loggingOut))

        case .authorizationStateClosing, .authorizationStateClosed:
            eventContinuation.yield(.authorizationState(.closed))

        default:
            break
        }
    }

    private func sendTdlibParametersIfNeeded() async {
        guard !tdlibParametersSent, let client, let creds = activeCredentials else { return }
        tdlibParametersSent = true

        do {
            let dbDir = try directoryManager.tdlibDatabaseDirectory(for: activeAccountKey)
            let filesDir = try directoryManager.tdlibFilesDirectory(for: activeAccountKey)
            let encryptionKey = try getOrCreateTDLibEncryptionKey(accountKey: activeAccountKey)

            let deviceModel = await MainActor.run { Self.currentDeviceModel() }
            let sysVersion = await MainActor.run { Self.currentSystemVersion() }
            let langCode = Locale.preferredLanguages.first?.prefix(2).description ?? "en"

            _ = try await client.setTdlibParameters(
                apiHash: creds.apiHash,
                apiId: creds.apiId,
                applicationVersion: "1.0.0",
                databaseDirectory: dbDir.path,
                databaseEncryptionKey: encryptionKey,
                deviceModel: deviceModel,
                filesDirectory: filesDir.path,
                systemLanguageCode: langCode,
                systemVersion: sysVersion,
                useChatInfoDatabase: true,
                useFileDatabase: true,
                useMessageDatabase: true,
                useSecretChats: false,
                useTestDc: currentProxyConfig.useTestDC
            )
        } catch {
            tdlibParametersSent = false
            TGLog.error("TelegramClient", "Failed to initialize TDLib parameters: \(error.localizedDescription)")
        }
    }

    private func awaitMessageConfirmation(
        initialMessage: Message,
        localPath: String?,
        expectedSize: Int64,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> TelegramMessageRecord {
        // If already delivered (sendingState == nil), return immediately
        if initialMessage.sendingState == nil {
            return Self.mapMessage(initialMessage)
        }
        if case .messageSendingStateFailed(let failed) = initialMessage.sendingState {
            throw mapTDLibError(failed.error)
        }

        return try await withCheckedThrowingContinuation { continuation in
            pendingSends[initialMessage.id] = PendingSend(
                localFilePath: localPath,
                expectedSize: expectedSize,
                progress: progress,
                continuation: continuation
            )
        }
    }

    private func cancelDownload(fileId: Int) async {
        if let waiters = pendingDownloads.removeValue(forKey: fileId) {
            for w in waiters {
                w.continuation.resume(throwing: TGDriveError.cancelled)
            }
        }
        if let client {
            _ = try? await client.cancelDownloadFile(fileId: fileId, onlyIfPending: false)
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

    private enum LocalNetworkKind: Sendable {
        case none
        case wifi
        case mobile
        case other
    }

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
        self.pathMonitor = monitor
    }

    private func stopNetworkMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func updateTDLibNetworkType(_ kind: LocalNetworkKind) async {
        guard let client else { return }
        let tdNetType: NetworkType
        switch kind {
        case .none: tdNetType = .networkTypeNone
        case .wifi: tdNetType = .networkTypeWiFi
        case .mobile: tdNetType = .networkTypeMobile
        case .other: tdNetType = .networkTypeOther
        }
        _ = try? await client.setNetworkType(type: tdNetType)
    }

    // MARK: - Guards & Mappers

    private func requireClient() throws -> TDLibClient {
        guard let client else {
            throw TGDriveError.notAuthenticated
        }
        return client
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

    private func mapTDLibCall<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            throw mapError(error)
        }
    }

    private func mapError(_ error: Swift.Error) -> TGDriveError {
        if let tgErr = error as? TGDriveError { return tgErr }
        if let tdErr = error as? TDLibKit.Error { return mapTDLibError(tdErr) }
        return .telegramError(code: -1, message: error.localizedDescription)
    }

    private func mapTDLibError(_ err: TDLibKit.Error) -> TGDriveError {
        if err.code == 429 || err.message.localizedCaseInsensitiveContains("FLOOD_WAIT") || err.message.localizedCaseInsensitiveContains("retry after") {
            let digits = err.message
                .components(separatedBy: CharacterSet.decimalDigits.inverted)
                .compactMap(Int.init)
                .last ?? 30
            return .floodWait(seconds: max(1, digits))
        }
        return .telegramError(code: err.code, message: err.message)
    }

    private func mapConnectionState(_ state: ConnectionState) -> TelegramConnectionStatus {
        if currentProxyConfig.isEnabled && currentProxyEndpoint == nil {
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

    private static func mapMessage(_ msg: Message) -> TelegramMessageRecord {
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

    private static func mapFile(_ file: File) -> TelegramFileInfo {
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
