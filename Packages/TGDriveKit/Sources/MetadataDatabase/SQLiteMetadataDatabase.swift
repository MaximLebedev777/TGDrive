import Foundation
import SQLite3
import StorageManager
import TGDriveModels

private var SQLITE_TRANSIENT: sqlite3_destructor_type? {
    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}

private final class SQLiteConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pointer: OpaquePointer?

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    var raw: OpaquePointer? {
        lock.lock()
        defer { lock.unlock() }
        return pointer
    }

    func close() {
        lock.lock()
        let ptr = pointer
        pointer = nil
        lock.unlock()
        if let ptr {
            sqlite3_close_v2(ptr)
        }
    }

    deinit {
        close()
    }
}

/// Actor-isolated SQLite3 metadata store compatible with iOS 16.0+.
/// Stores cloud channel binding, synced items, multi-part manifests, and persistent sync queue.
public actor SQLiteMetadataDatabase {
    private let connectionBox: SQLiteConnectionBox
    public let databaseURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        let parent = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let openResult = sqlite3_open_v2(databaseURL.path, &connection, flags, nil)
        guard openResult == SQLITE_OK, let connection else {
            let errMsg = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(openResult))"
            if let connection { sqlite3_close(connection) }
            throw TGDriveError.databaseError(errMsg)
        }
        self.connectionBox = SQLiteConnectionBox(connection)

        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: databaseURL.path
        )

        try Self.bootstrapSchema(db: connection)
    }

    public func close() {
        connectionBox.close()
    }

    // MARK: - Schema Setup

    private static func bootstrapSchema(db: OpaquePointer) throws {
        let statements = [
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = NORMAL;",
            "PRAGMA foreign_keys = ON;",
            """
            CREATE TABLE IF NOT EXISTS cloud_binding (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                chat_id INTEGER NOT NULL,
                supergroup_id INTEGER NOT NULL,
                cloud_uuid TEXT NOT NULL,
                title TEXT NOT NULL,
                service_message_id INTEGER NOT NULL,
                linked_at REAL NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS media_items (
                item_uuid TEXT PRIMARY KEY,
                photo_local_id TEXT,
                media_kind TEXT NOT NULL,
                original_filename TEXT NOT NULL,
                original_uttype TEXT NOT NULL,
                original_size INTEGER NOT NULL,
                original_sha256 TEXT NOT NULL,
                created_at REAL,
                uploaded_at REAL NOT NULL,
                pixel_width INTEGER NOT NULL DEFAULT 0,
                pixel_height INTEGER NOT NULL DEFAULT 0,
                duration_seconds REAL NOT NULL DEFAULT 0,
                is_archived INTEGER NOT NULL DEFAULT 0,
                is_encrypted INTEGER NOT NULL DEFAULT 0,
                encryption_json TEXT,
                manifest_message_id INTEGER,
                manifest_remote_unique_id TEXT,
                status TEXT NOT NULL,
                error_message TEXT,
                local_deleted_at REAL,
                part_count INTEGER NOT NULL DEFAULT 1,
                total_uploaded_bytes INTEGER NOT NULL DEFAULT 0
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_media_items_photo_local_id ON media_items(photo_local_id);",
            "CREATE INDEX IF NOT EXISTS idx_media_items_sha256 ON media_items(original_sha256);",
            "CREATE INDEX IF NOT EXISTS idx_media_items_status ON media_items(status);",
            """
            CREATE TABLE IF NOT EXISTS media_parts (
                item_uuid TEXT NOT NULL,
                part_index INTEGER NOT NULL,
                filename TEXT NOT NULL,
                plaintext_size INTEGER NOT NULL,
                uploaded_size INTEGER NOT NULL,
                plaintext_sha256 TEXT NOT NULL,
                uploaded_sha256 TEXT NOT NULL,
                telegram_message_id INTEGER NOT NULL,
                telegram_file_id INTEGER NOT NULL,
                telegram_remote_unique_id TEXT NOT NULL,
                is_confirmed INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (item_uuid, part_index),
                FOREIGN KEY (item_uuid) REFERENCES media_items(item_uuid) ON DELETE CASCADE
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS sync_queue (
                photo_local_id TEXT PRIMARY KEY,
                item_uuid TEXT NOT NULL,
                media_kind TEXT NOT NULL,
                state TEXT NOT NULL,
                attempts INTEGER NOT NULL DEFAULT 0,
                last_error TEXT,
                enqueued_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            """
        ]

        for sql in statements {
            try executeSimple(db: db, sql: sql)
        }
    }

    // MARK: - Cloud Binding

    public func saveCloudBinding(_ binding: CloudBinding) throws {
        let db = try requireDB()
        let sql = """
        INSERT INTO cloud_binding (id, chat_id, supergroup_id, cloud_uuid, title, service_message_id, linked_at)
        VALUES (1, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            chat_id = excluded.chat_id,
            supergroup_id = excluded.supergroup_id,
            cloud_uuid = excluded.cloud_uuid,
            title = excluded.title,
            service_message_id = excluded.service_message_id,
            linked_at = excluded.linked_at;
        """
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, binding.chatId)
        sqlite3_bind_int64(stmt, 2, binding.supergroupId)
        sqlite3_bind_text(stmt, 3, binding.cloudUUID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, binding.title, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 5, binding.serviceMessageId)
        sqlite3_bind_double(stmt, 6, binding.linkedAt.timeIntervalSince1970)

        try stepDone(db: db, stmt: stmt)
    }

    public func fetchCloudBinding() throws -> CloudBinding? {
        let db = try requireDB()
        let sql = "SELECT chat_id, supergroup_id, cloud_uuid, title, service_message_id, linked_at FROM cloud_binding WHERE id = 1;"
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }

        if sqlite3_step(stmt) == SQLITE_ROW {
            return CloudBinding(
                chatId: sqlite3_column_int64(stmt, 0),
                supergroupId: sqlite3_column_int64(stmt, 1),
                cloudUUID: columnString(stmt, 2),
                title: columnString(stmt, 3),
                serviceMessageId: sqlite3_column_int64(stmt, 4),
                linkedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
            )
        }
        return nil
    }

    public func clearCloudBinding() throws {
        let db = try requireDB()
        try Self.executeSimple(db: db, sql: "DELETE FROM cloud_binding;")
    }

    // MARK: - Media Items & Parts

    public func upsertItem(_ item: CloudItemRecord) throws {
        let db = try requireDB()
        try Self.executeSimple(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let encryptionJSON: String?
            if let enc = item.encryption {
                let data = try encoder.encode(enc)
                encryptionJSON = String(data: data, encoding: .utf8)
            } else {
                encryptionJSON = nil
            }

            let sql = """
            INSERT INTO media_items (
                item_uuid, photo_local_id, media_kind, original_filename, original_uttype,
                original_size, original_sha256, created_at, uploaded_at, pixel_width,
                pixel_height, duration_seconds, is_archived, is_encrypted, encryption_json,
                manifest_message_id, manifest_remote_unique_id, status, error_message,
                local_deleted_at, part_count, total_uploaded_bytes
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(item_uuid) DO UPDATE SET
                photo_local_id = COALESCE(excluded.photo_local_id, media_items.photo_local_id),
                media_kind = excluded.media_kind,
                original_filename = excluded.original_filename,
                original_uttype = excluded.original_uttype,
                original_size = excluded.original_size,
                original_sha256 = excluded.original_sha256,
                created_at = COALESCE(excluded.created_at, media_items.created_at),
                uploaded_at = excluded.uploaded_at,
                pixel_width = excluded.pixel_width,
                pixel_height = excluded.pixel_height,
                duration_seconds = excluded.duration_seconds,
                is_archived = excluded.is_archived,
                is_encrypted = excluded.is_encrypted,
                encryption_json = excluded.encryption_json,
                manifest_message_id = excluded.manifest_message_id,
                manifest_remote_unique_id = excluded.manifest_remote_unique_id,
                status = excluded.status,
                error_message = excluded.error_message,
                local_deleted_at = COALESCE(excluded.local_deleted_at, media_items.local_deleted_at),
                part_count = excluded.part_count,
                total_uploaded_bytes = excluded.total_uploaded_bytes;
            """
            var stmt: OpaquePointer?
            try prepare(db: db, sql: sql, stmt: &stmt)
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, item.itemUUID, -1, SQLITE_TRANSIENT)
            bindOptionalText(stmt, 2, item.photoLocalId)
            sqlite3_bind_text(stmt, 3, item.mediaKind.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, item.originalFilename, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 5, item.originalUTType, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 6, item.originalSize)
            sqlite3_bind_text(stmt, 7, item.originalSHA256, -1, SQLITE_TRANSIENT)
            bindOptionalDouble(stmt, 8, item.createdAt?.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 9, item.uploadedAt.timeIntervalSince1970)
            sqlite3_bind_int(stmt, 10, Int32(item.pixelWidth))
            sqlite3_bind_int(stmt, 11, Int32(item.pixelHeight))
            sqlite3_bind_double(stmt, 12, item.durationSeconds)
            sqlite3_bind_int(stmt, 13, item.isArchived ? 1 : 0)
            sqlite3_bind_int(stmt, 14, item.isEncrypted ? 1 : 0)
            bindOptionalText(stmt, 15, encryptionJSON)
            bindOptionalInt64(stmt, 16, item.manifestMessageId)
            bindOptionalText(stmt, 17, item.manifestRemoteUniqueId)
            sqlite3_bind_text(stmt, 18, item.status.rawValue, -1, SQLITE_TRANSIENT)
            bindOptionalText(stmt, 19, item.errorMessage)
            bindOptionalDouble(stmt, 20, item.localDeletedAt?.timeIntervalSince1970)
            sqlite3_bind_int(stmt, 21, Int32(item.partCount))
            sqlite3_bind_int64(stmt, 22, item.totalUploadedBytes)

            try stepDone(db: db, stmt: stmt)

            for part in item.parts {
                try upsertPartUnlocked(db: db, part: part)
            }

            try Self.executeSimple(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeSimple(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func upsertPart(_ part: CloudPartRecord) throws {
        let db = try requireDB()
        try upsertPartUnlocked(db: db, part: part)
    }

    private func upsertPartUnlocked(db: OpaquePointer, part: CloudPartRecord) throws {
        let sql = """
        INSERT INTO media_parts (
            item_uuid, part_index, filename, plaintext_size, uploaded_size,
            plaintext_sha256, uploaded_sha256, telegram_message_id,
            telegram_file_id, telegram_remote_unique_id, is_confirmed
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(item_uuid, part_index) DO UPDATE SET
            filename = excluded.filename,
            plaintext_size = excluded.plaintext_size,
            uploaded_size = excluded.uploaded_size,
            plaintext_sha256 = excluded.plaintext_sha256,
            uploaded_sha256 = excluded.uploaded_sha256,
            telegram_message_id = excluded.telegram_message_id,
            telegram_file_id = excluded.telegram_file_id,
            telegram_remote_unique_id = excluded.telegram_remote_unique_id,
            is_confirmed = excluded.is_confirmed;
        """
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, part.itemUUID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(part.partIndex))
        sqlite3_bind_text(stmt, 3, part.filename, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 4, part.plaintextSize)
        sqlite3_bind_int64(stmt, 5, part.uploadedSize)
        sqlite3_bind_text(stmt, 6, part.plaintextSHA256, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, part.uploadedSHA256, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 8, part.telegramMessageId)
        sqlite3_bind_int(stmt, 9, Int32(part.telegramFileId))
        sqlite3_bind_text(stmt, 10, part.telegramRemoteUniqueId, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 11, part.isConfirmed ? 1 : 0)

        try stepDone(db: db, stmt: stmt)
    }

    public func fetchItem(byUUID itemUUID: String) throws -> CloudItemRecord? {
        let db = try requireDB()
        let items = try queryItems(db: db, whereClause: "item_uuid = ?", bind: { stmt in
            sqlite3_bind_text(stmt, 1, itemUUID, -1, SQLITE_TRANSIENT)
        })
        return items.first
    }

    public func fetchSyncedItem(byPhotoLocalId localId: String) throws -> CloudItemRecord? {
        let db = try requireDB()
        let items = try queryItems(
            db: db,
            whereClause: "photo_local_id = ? AND status = 'synced'",
            bind: { stmt in
                sqlite3_bind_text(stmt, 1, localId, -1, SQLITE_TRANSIENT)
            }
        )
        return items.first(where: { $0.isFullyVerifiedSynced })
    }

    public func fetchSyncedItem(bySHA256 sha256: String) throws -> CloudItemRecord? {
        let db = try requireDB()
        let items = try queryItems(
            db: db,
            whereClause: "original_sha256 = ? AND status = 'synced'",
            bind: { stmt in
                sqlite3_bind_text(stmt, 1, sha256, -1, SQLITE_TRANSIENT)
            }
        )
        return items.first(where: { $0.isFullyVerifiedSynced })
    }

    /// Associates an existing cloud record (e.g. recovered after reinstall) with a local PhotoKit asset ID.
    public func attachPhotoLocalId(_ localId: String, toItemUUID itemUUID: String) throws {
        let db = try requireDB()
        let sql = "UPDATE media_items SET photo_local_id = ?, local_deleted_at = NULL WHERE item_uuid = ?;"
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, localId, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, itemUUID, -1, SQLITE_TRANSIENT)
        try stepDone(db: db, stmt: stmt)
    }

    public func markLocalDeleted(itemUUIDs: [String], deletedAt: Date = Date()) throws {
        guard !itemUUIDs.isEmpty else { return }
        let db = try requireDB()
        try Self.executeSimple(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let sql = "UPDATE media_items SET local_deleted_at = ? WHERE item_uuid = ?;"
            var stmt: OpaquePointer?
            try prepare(db: db, sql: sql, stmt: &stmt)
            defer { sqlite3_finalize(stmt) }
            for uuid in itemUUIDs {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_double(stmt, 1, deletedAt.timeIntervalSince1970)
                sqlite3_bind_text(stmt, 2, uuid, -1, SQLITE_TRANSIENT)
                try stepDone(db: db, stmt: stmt)
            }
            try Self.executeSimple(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeSimple(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func fetchAllSyncedItems(filterKind: MediaKind? = nil, encryptedOnly: Bool = false) throws -> [CloudItemRecord] {
        let db = try requireDB()
        var conditions = ["status = 'synced'"]
        if let filterKind {
            conditions.append("media_kind = '\(filterKind.rawValue)'")
        }
        if encryptedOnly {
            conditions.append("is_encrypted = 1")
        }
        return try queryItems(
            db: db,
            whereClause: conditions.joined(separator: " AND "),
            orderBy: "uploaded_at DESC"
        )
    }

    public func fetchItemsEligibleForFreeSpace() throws -> [CloudItemRecord] {
        let db = try requireDB()
        let items = try queryItems(
            db: db,
            whereClause: "status = 'synced' AND photo_local_id IS NOT NULL AND local_deleted_at IS NULL",
            orderBy: "original_size DESC"
        )
        return items.filter { $0.isFullyVerifiedSynced }
    }

    public func fetchStatsSummary() throws -> CloudStatsSummary {
        let db = try requireDB()
        let sql = """
        SELECT
            SUM(CASE WHEN media_kind = 'photo' THEN 1 ELSE 0 END),
            SUM(CASE WHEN media_kind = 'video' THEN 1 ELSE 0 END),
            COALESCE(SUM(original_size), 0),
            SUM(CASE WHEN is_encrypted = 1 THEN 1 ELSE 0 END)
        FROM media_items
        WHERE status = 'synced';
        """
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }

        if sqlite3_step(stmt) == SQLITE_ROW {
            return CloudStatsSummary(
                syncedPhotosCount: Int(sqlite3_column_int64(stmt, 0)),
                syncedVideosCount: Int(sqlite3_column_int64(stmt, 1)),
                totalSyncedBytes: sqlite3_column_int64(stmt, 2),
                encryptedItemsCount: Int(sqlite3_column_int64(stmt, 3))
            )
        }
        return CloudStatsSummary()
    }

    public func clearAllMediaItems() throws {
        let db = try requireDB()
        try Self.executeSimple(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            try Self.executeSimple(db: db, sql: "DELETE FROM media_parts;")
            try Self.executeSimple(db: db, sql: "DELETE FROM media_items;")
            try Self.executeSimple(db: db, sql: "DELETE FROM sync_queue;")
            try Self.executeSimple(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeSimple(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    // MARK: - Persistent Sync Queue

    public struct SyncQueueEntry: Sendable, Equatable {
        public let photoLocalId: String
        public let itemUUID: String
        public let mediaKind: MediaKind
        public let state: SyncItemStatus
        public let attempts: Int
        public let lastError: String?

        public init(
            photoLocalId: String,
            itemUUID: String,
            mediaKind: MediaKind,
            state: SyncItemStatus,
            attempts: Int,
            lastError: String?
        ) {
            self.photoLocalId = photoLocalId
            self.itemUUID = itemUUID
            self.mediaKind = mediaKind
            self.state = state
            self.attempts = attempts
            self.lastError = lastError
        }
    }

    public func enqueueSyncItem(photoLocalId: String, itemUUID: String, mediaKind: MediaKind) throws {
        let db = try requireDB()
        let now = Date().timeIntervalSince1970
        let sql = """
        INSERT INTO sync_queue (photo_local_id, item_uuid, media_kind, state, attempts, last_error, enqueued_at, updated_at)
        VALUES (?, ?, ?, 'pending', 0, NULL, ?, ?)
        ON CONFLICT(photo_local_id) DO UPDATE SET
            state = 'pending',
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, photoLocalId, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, itemUUID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, mediaKind.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 4, now)
        sqlite3_bind_double(stmt, 5, now)
        try stepDone(db: db, stmt: stmt)
    }

    public func updateSyncQueueState(photoLocalId: String, state: SyncItemStatus, incrementAttempt: Bool = false, error: String? = nil) throws {
        let db = try requireDB()
        let sql = """
        UPDATE sync_queue
        SET state = ?,
            attempts = attempts + ?,
            last_error = ?,
            updated_at = ?
        WHERE photo_local_id = ?;
        """
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, state.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, incrementAttempt ? 1 : 0)
        bindOptionalText(stmt, 3, error)
        sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        sqlite3_bind_text(stmt, 5, photoLocalId, -1, SQLITE_TRANSIENT)
        try stepDone(db: db, stmt: stmt)
    }

    public func removeSyncQueueEntry(photoLocalId: String) throws {
        let db = try requireDB()
        let sql = "DELETE FROM sync_queue WHERE photo_local_id = ?;"
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, photoLocalId, -1, SQLITE_TRANSIENT)
        try stepDone(db: db, stmt: stmt)
    }

    public func fetchPendingSyncQueue() throws -> [SyncQueueEntry] {
        let db = try requireDB()
        let sql = "SELECT photo_local_id, item_uuid, media_kind, state, attempts, last_error FROM sync_queue WHERE state != 'synced' ORDER BY enqueued_at ASC;"
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        var rows: [SyncQueueEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let kind = MediaKind(rawValue: columnString(stmt, 2)) ?? .photo
            let state = SyncItemStatus(rawValue: columnString(stmt, 3)) ?? .pending
            rows.append(SyncQueueEntry(
                photoLocalId: columnString(stmt, 0),
                itemUUID: columnString(stmt, 1),
                mediaKind: kind,
                state: state,
                attempts: Int(sqlite3_column_int(stmt, 4)),
                lastError: columnOptionalString(stmt, 5)
            ))
        }
        return rows
    }

    // MARK: - Private Query Helpers

    private func queryItems(
        db: OpaquePointer,
        whereClause: String,
        orderBy: String = "uploaded_at DESC",
        bind: ((OpaquePointer?) -> Void)? = nil
    ) throws -> [CloudItemRecord] {
        let sql = """
        SELECT
            item_uuid, photo_local_id, media_kind, original_filename, original_uttype,
            original_size, original_sha256, created_at, uploaded_at, pixel_width,
            pixel_height, duration_seconds, is_archived, is_encrypted, encryption_json,
            manifest_message_id, manifest_remote_unique_id, status, error_message,
            local_deleted_at, part_count, total_uploaded_bytes
        FROM media_items
        WHERE \(whereClause)
        ORDER BY \(orderBy);
        """
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        bind?(stmt)

        var items: [CloudItemRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let uuid = columnString(stmt, 0)
            let encryptionJSON = columnOptionalString(stmt, 14)
            let encryption: EncryptionMetadata? = encryptionJSON
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? decoder.decode(EncryptionMetadata.self, from: $0) }
            let parts = try fetchPartsUnlocked(db: db, itemUUID: uuid)

            items.append(CloudItemRecord(
                itemUUID: uuid,
                photoLocalId: columnOptionalString(stmt, 1),
                mediaKind: MediaKind(rawValue: columnString(stmt, 2)) ?? .photo,
                originalFilename: columnString(stmt, 3),
                originalUTType: columnString(stmt, 4),
                originalSize: sqlite3_column_int64(stmt, 5),
                originalSHA256: columnString(stmt, 6),
                createdAt: columnOptionalDate(stmt, 7),
                uploadedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)),
                pixelWidth: Int(sqlite3_column_int(stmt, 9)),
                pixelHeight: Int(sqlite3_column_int(stmt, 10)),
                durationSeconds: sqlite3_column_double(stmt, 11),
                isArchived: sqlite3_column_int(stmt, 12) != 0,
                isEncrypted: sqlite3_column_int(stmt, 13) != 0,
                encryption: encryption,
                manifestMessageId: columnOptionalInt64(stmt, 15),
                manifestRemoteUniqueId: columnOptionalString(stmt, 16),
                status: SyncItemStatus(rawValue: columnString(stmt, 17)) ?? .pending,
                errorMessage: columnOptionalString(stmt, 18),
                localDeletedAt: columnOptionalDate(stmt, 19),
                partCount: Int(sqlite3_column_int(stmt, 20)),
                totalUploadedBytes: sqlite3_column_int64(stmt, 21),
                parts: parts
            ))
        }
        return items
    }

    private func fetchPartsUnlocked(db: OpaquePointer, itemUUID: String) throws -> [CloudPartRecord] {
        let sql = """
        SELECT
            item_uuid, part_index, filename, plaintext_size, uploaded_size,
            plaintext_sha256, uploaded_sha256, telegram_message_id,
            telegram_file_id, telegram_remote_unique_id, is_confirmed
        FROM media_parts
        WHERE item_uuid = ?
        ORDER BY part_index ASC;
        """
        var stmt: OpaquePointer?
        try prepare(db: db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, itemUUID, -1, SQLITE_TRANSIENT)

        var parts: [CloudPartRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            parts.append(CloudPartRecord(
                itemUUID: columnString(stmt, 0),
                partIndex: Int(sqlite3_column_int(stmt, 1)),
                filename: columnString(stmt, 2),
                plaintextSize: sqlite3_column_int64(stmt, 3),
                uploadedSize: sqlite3_column_int64(stmt, 4),
                plaintextSHA256: columnString(stmt, 5),
                uploadedSHA256: columnString(stmt, 6),
                telegramMessageId: sqlite3_column_int64(stmt, 7),
                telegramFileId: Int(sqlite3_column_int(stmt, 8)),
                telegramRemoteUniqueId: columnString(stmt, 9),
                isConfirmed: sqlite3_column_int(stmt, 10) != 0
            ))
        }
        return parts
    }

    // MARK: - SQLite C API Helpers

    private func requireDB() throws -> OpaquePointer {
        guard let db = connectionBox.raw else {
            throw TGDriveError.databaseError("Database connection is closed")
        }
        return db
    }

    private static func executeSimple(db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw TGDriveError.databaseError(msg)
        }
    }

    private func prepare(db: OpaquePointer, sql: String, stmt: inout OpaquePointer?) throws {
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw TGDriveError.databaseError("Prepare failed: \(msg)")
        }
    }

    private func stepDone(db: OpaquePointer, stmt: OpaquePointer?) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw TGDriveError.databaseError("Step failed (\(rc)): \(msg)")
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func bindOptionalInt64(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Int64?) {
        if let value {
            sqlite3_bind_int64(stmt, idx, value)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, idx, value)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func columnString(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cStr)
    }

    private func columnOptionalString(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, idx) else {
            return nil
        }
        return String(cString: cStr)
    }

    private func columnOptionalInt64(_ stmt: OpaquePointer?, _ idx: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, idx)
    }

    private func columnOptionalDate(_ stmt: OpaquePointer?, _ idx: Int32) -> Date? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(stmt, idx))
    }
}
