import Foundation
import ProxyManager
import TGDriveModels

// MARK: - Sendable Telegram Boundary Models

public struct TelegramFileInfo: Sendable, Equatable {
    public let fileId: Int
    public let size: Int64
    public let expectedSize: Int64
    public let localPath: String
    public let isDownloadingActive: Bool
    public let isDownloadingCompleted: Bool
    public let downloadedSize: Int64
    public let remoteId: String
    public let remoteUniqueId: String
    public let isUploadingActive: Bool
    public let isUploadingCompleted: Bool
    public let uploadedSize: Int64

    public init(
        fileId: Int,
        size: Int64,
        expectedSize: Int64,
        localPath: String,
        isDownloadingActive: Bool,
        isDownloadingCompleted: Bool,
        downloadedSize: Int64,
        remoteId: String,
        remoteUniqueId: String,
        isUploadingActive: Bool,
        isUploadingCompleted: Bool,
        uploadedSize: Int64
    ) {
        self.fileId = fileId
        self.size = size
        self.expectedSize = expectedSize
        self.localPath = localPath
        self.isDownloadingActive = isDownloadingActive
        self.isDownloadingCompleted = isDownloadingCompleted
        self.downloadedSize = downloadedSize
        self.remoteId = remoteId
        self.remoteUniqueId = remoteUniqueId
        self.isUploadingActive = isUploadingActive
        self.isUploadingCompleted = isUploadingCompleted
        self.uploadedSize = uploadedSize
    }
}

public struct TelegramDocumentPayload: Sendable, Equatable {
    public let fileName: String
    public let mimeType: String
    public let caption: String
    public let file: TelegramFileInfo

    public init(fileName: String, mimeType: String, caption: String, file: TelegramFileInfo) {
        self.fileName = fileName
        self.mimeType = mimeType
        self.caption = caption
        self.file = file
    }
}

public enum TelegramMessageKind: Sendable, Equatable {
    case text(String)
    case document(TelegramDocumentPayload)
    case other
}

public struct TelegramMessageRecord: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let chatId: Int64
    public let date: Date
    public let content: TelegramMessageKind

    public init(id: Int64, chatId: Int64, date: Date, content: TelegramMessageKind) {
        self.id = id
        self.chatId = chatId
        self.date = date
        self.content = content
    }
}

public struct TelegramChatSummary: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let title: String
    public let supergroupId: Int64?
    public let isChannel: Bool

    public init(id: Int64, title: String, supergroupId: Int64?, isChannel: Bool) {
        self.id = id
        self.title = title
        self.supergroupId = supergroupId
        self.isChannel = isChannel
    }
}

public struct TelegramSupergroupInfo: Sendable, Equatable {
    public let id: Int64
    public let isChannel: Bool
    public let isPrivate: Bool
    public let isCreatorOrAdmin: Bool
    public let createdDate: Date

    public init(
        id: Int64,
        isChannel: Bool,
        isPrivate: Bool,
        isCreatorOrAdmin: Bool,
        createdDate: Date
    ) {
        self.id = id
        self.isChannel = isChannel
        self.isPrivate = isPrivate
        self.isCreatorOrAdmin = isCreatorOrAdmin
        self.createdDate = createdDate
    }
}

public struct TelegramUploadConfirmation: Sendable, Equatable {
    public let messageId: Int64
    public let fileId: Int
    public let remoteUniqueId: String
    public let uploadedSize: Int64

    public init(messageId: Int64, fileId: Int, remoteUniqueId: String, uploadedSize: Int64) {
        self.messageId = messageId
        self.fileId = fileId
        self.remoteUniqueId = remoteUniqueId
        self.uploadedSize = uploadedSize
    }
}

public enum TelegramEvent: Sendable, Equatable {
    case authorizationState(TelegramAuthStep)
    case connectionState(TelegramConnectionStatus)
    case fileUpdated(TelegramFileInfo)
}

/// Abstract protocol for Telegram MTProto client operations.
/// Backed in production by `TDLibTelegramClient` (real TDLib 1.8.71 MTProto) and mockable for unit tests.
public protocol TelegramClientProtocol: Sendable {
    var events: AsyncStream<TelegramEvent> { get }

    func startSession(
        credentials: TelegramAPICredentials,
        accountKey: String,
        proxyConfig: TGProxyConfiguration,
        proxyEndpoint: LocalTGWSProxyServer.EndpointInfo?
    ) async throws

    func applyProxyTransport(
        proxyConfig: TGProxyConfiguration,
        endpoint: LocalTGWSProxyServer.EndpointInfo?
    ) async throws

    func submitPhoneNumber(_ phoneNumber: String) async throws
    func submitAuthenticationCode(_ code: String) async throws
    func resendAuthenticationCode() async throws
    func submitPassword(_ password: String) async throws
    func logOut() async throws
    func closeClient() async

    func getCurrentUser() async throws -> TelegramAccountProfile
    func effectiveMaxUploadFileSizeBytes() async -> Int64

    func loadAllChatIds() async throws -> [Int64]
    func getChat(chatId: Int64) async throws -> TelegramChatSummary
    func getSupergroup(supergroupId: Int64) async throws -> TelegramSupergroupInfo

    func createPrivateChannel(title: String, description: String) async throws -> TelegramChatSummary
    func sendTextMessage(chatId: Int64, text: String) async throws -> TelegramMessageRecord

    /// Sends a local file strictly as an uncompressed Telegram Document and waits until Telegram
    /// servers confirm delivery (`updateMessageSendSucceeded`).
    func sendDocument(
        chatId: Int64,
        localFileURL: URL,
        caption: String,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> TelegramUploadConfirmation

    func getChatHistory(chatId: Int64, fromMessageId: Int64, limit: Int) async throws -> [TelegramMessageRecord]
    func getMessage(chatId: Int64, messageId: Int64) async throws -> TelegramMessageRecord?

    /// Downloads a Telegram file by fileId (resolved from message) to a verified local path.
    func downloadDocument(
        chatId: Int64,
        messageId: Int64,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> URL

    func deleteLocalTDLibFileCache(fileId: Int) async
}
