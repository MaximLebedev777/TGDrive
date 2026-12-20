import Foundation
import TelegramClient
import TGDriveModels

public enum CloudDiscoveryOutcome: Sendable, Equatable {
    case notFound
    case foundSingle(CloudChannelCandidate)
    case foundMultiple([CloudChannelCandidate])
}

/// Discovers existing TGDrive private cloud channels across the authenticated Telegram account.
///
/// Designed for reliable reinstall recovery:
/// - Does NOT rely solely on channel title ("TGDrive").
/// - Verifies channel is a private supergroup channel owned/administered by the user.
/// - Scans earliest messages to verify the canonical `TGDrive service channel` marker AND valid `tgdrive_uuid`.
/// - Returns all matching candidates so ambiguous multi-cloud setups prompt explicit user selection.
public actor CloudDiscoveryService {
    public static let defaultChannelTitle = "TGDrive"
    private let telegramClient: any TelegramClientProtocol

    public init(telegramClient: any TelegramClientProtocol) {
        self.telegramClient = telegramClient
    }

    public func discoverClouds() async throws -> CloudDiscoveryOutcome {
        let chatIds = try await telegramClient.loadAllChatIds()
        var candidates: [CloudChannelCandidate] = []

        for chatId in chatIds {
            try Task.checkCancellation()
            guard let chat = try? await telegramClient.getChat(chatId: chatId),
                  chat.isChannel,
                  let supergroupId = chat.supergroupId else {
                continue
            }

            // Title heuristic: inspect channels named "TGDrive" (case-insensitive prefix)
            let normalizedTitle = chat.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalizedTitle.localizedCaseInsensitiveCompare(Self.defaultChannelTitle) == .orderedSame
                || normalizedTitle.lowercased().hasPrefix("tgdrive") else {
                continue
            }

            guard let sg = try? await telegramClient.getSupergroup(supergroupId: supergroupId),
                  sg.isChannel,
                  sg.isPrivate,
                  sg.isCreatorOrAdmin else {
                continue
            }

            // Verify canonical service marker message and TGDrive UUID
            if let verified = try await findServiceMarker(inChatId: chat.id) {
                candidates.append(CloudChannelCandidate(
                    chatId: chat.id,
                    supergroupId: supergroupId,
                    title: chat.title,
                    cloudUUID: verified.marker.tgdriveUUID,
                    serviceMessageId: verified.messageId,
                    createdAt: verified.marker.createdAt,
                    isPrivate: sg.isPrivate
                ))
            }
        }

        // Deterministic sort: oldest created cloud first
        candidates.sort { $0.createdAt < $1.createdAt }

        switch candidates.count {
        case 0:
            return .notFound
        case 1:
            return .foundSingle(candidates[0])
        default:
            return .foundMultiple(candidates)
        }
    }

    /// Verifies that an already-known `CloudBinding` still exists and contains its expected service marker.
    public func verifyBinding(_ binding: CloudBinding) async throws -> Bool {
        guard let chat = try? await telegramClient.getChat(chatId: binding.chatId),
              chat.isChannel,
              let sgId = chat.supergroupId,
              let sg = try? await telegramClient.getSupergroup(supergroupId: sgId),
              sg.isPrivate,
              sg.isCreatorOrAdmin else {
            return false
        }

        if let direct = try await telegramClient.getMessage(chatId: binding.chatId, messageId: binding.serviceMessageId),
           case .text(let text) = direct.content,
           let marker = CloudServiceMarker.parse(from: text),
           marker.tgdriveUUID.lowercased() == binding.cloudUUID.lowercased() {
            return true
        }

        // Fallback: scan earliest messages in case message ID shifted
        if let verified = try await findServiceMarker(inChatId: binding.chatId),
           verified.marker.tgdriveUUID.lowercased() == binding.cloudUUID.lowercased() {
            return true
        }
        return false
    }

    /// Walks backward through channel history down to the earliest messages to locate
    /// the canonical `TGDrive service channel` + UUID service marker.
    public func findServiceMarker(inChatId chatId: Int64) async throws -> (messageId: Int64, marker: CloudServiceMarker)? {
        var fromMessageId: Int64 = 0
        var pagesScanned = 0
        var oldestBatch: [TelegramMessageRecord] = []

        // Page back through history (capped safely at 150 pages = ~15,000 messages)
        while pagesScanned < 150 {
            try Task.checkCancellation()
            let batch = try await telegramClient.getChatHistory(
                chatId: chatId,
                fromMessageId: fromMessageId,
                limit: 100
            )
            if batch.isEmpty { break }

            // Check any text message in this batch immediately (handles channels with few messages fast!)
            for message in batch {
                if case .text(let text) = message.content,
                   let marker = CloudServiceMarker.parse(from: text) {
                    return (message.id, marker)
                }
            }

            oldestBatch = batch
            guard let oldest = batch.min(by: { $0.id < $1.id }),
                  oldest.id != fromMessageId else {
                break
            }
            fromMessageId = oldest.id
            pagesScanned += 1
        }

        // Double-check oldest fetched batch
        for message in oldestBatch.sorted(by: { $0.id < $1.id }) {
            if case .text(let text) = message.content,
               let marker = CloudServiceMarker.parse(from: text) {
                return (message.id, marker)
            }
        }
        return nil
    }
}
