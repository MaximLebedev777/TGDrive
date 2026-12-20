import Foundation
import TGDriveModels

/// Manages isolated per-account storage directories, file protection attributes,
/// disk space verification, and secure temporary file disposal.
public final class AccountDirectoryManager: Sendable {
    public let baseDirectory: URL

    public init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.baseDirectory = appSupport.appendingPathComponent("TGDrive", isDirectory: true)
        }
    }

    public func accountRoot(for accountKey: String) throws -> URL {
        let sanitized = sanitizeAccountKey(accountKey)
        let dir = baseDirectory
            .appendingPathComponent("Accounts", isDirectory: true)
            .appendingPathComponent(sanitized, isDirectory: true)
        try ensureProtectedDirectory(dir)
        return dir
    }

    public func tdlibDatabaseDirectory(for accountKey: String) throws -> URL {
        let dir = try accountRoot(for: accountKey).appendingPathComponent("tdlib_db", isDirectory: true)
        try ensureProtectedDirectory(dir)
        return dir
    }

    public func tdlibFilesDirectory(for accountKey: String) throws -> URL {
        let dir = try accountRoot(for: accountKey).appendingPathComponent("tdlib_files", isDirectory: true)
        try ensureProtectedDirectory(dir)
        return dir
    }

    public func metadataDatabaseURL(for accountKey: String) throws -> URL {
        try accountRoot(for: accountKey).appendingPathComponent("metadata.sqlite", isDirectory: false)
    }

    public func tempWorkDirectory(for accountKey: String) throws -> URL {
        let dir = try accountRoot(for: accountKey).appendingPathComponent("tmp_work", isDirectory: true)
        try ensureProtectedDirectory(dir)
        return dir
    }

    public func downloadsDirectory(for accountKey: String) throws -> URL {
        let dir = try accountRoot(for: accountKey).appendingPathComponent("downloads", isDirectory: true)
        try ensureProtectedDirectory(dir)
        return dir
    }

    public func makeTempFileURL(accountKey: String, prefix: String, ext: String) throws -> URL {
        let dir = try tempWorkDirectory(for: accountKey)
        let safePrefix = prefix.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        let safeExt = ext.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let name = safeExt.isEmpty
            ? "\(safePrefix)-\(UUID().uuidString)"
            : "\(safePrefix)-\(UUID().uuidString).\(safeExt)"
        return dir.appendingPathComponent(name, isDirectory: false)
    }

    public func makeTempSubdirectory(accountKey: String, prefix: String) throws -> URL {
        let dir = try tempWorkDirectory(for: accountKey)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try ensureProtectedDirectory(dir)
        return dir
    }

    /// Removes all leftover temporary files for an account (safe on launch / after crash).
    public func purgeTempFiles(for accountKey: String) {
        guard let dir = try? tempWorkDirectory(for: accountKey) else { return }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items {
            SecureFileDeleter.delete(at: item)
        }
    }

    /// Removes downloaded cache files and temp files for an account.
    public func purgeAccountTemporaryAndDownloadCaches(for accountKey: String) {
        purgeTempFiles(for: accountKey)
        if let downloads = try? downloadsDirectory(for: accountKey),
           let items = try? FileManager.default.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil) {
            for item in items {
                SecureFileDeleter.delete(at: item)
            }
        }
    }

    /// Completely wipes all local files for a given account (used on sign-out / account reset).
    public func wipeAccountDirectory(for accountKey: String) {
        let sanitized = sanitizeAccountKey(accountKey)
        let dir = baseDirectory
            .appendingPathComponent("Accounts", isDirectory: true)
            .appendingPathComponent(sanitized, isDirectory: true)
        SecureFileDeleter.delete(at: dir)
    }

    /// Returns available device storage in bytes using iOS important-usage capacity heuristic.
    public func availableDiskSpaceBytes() -> Int64 {
        let fm = FileManager.default
        let probeURL = fm.fileExists(atPath: baseDirectory.path)
            ? baseDirectory
            : URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? probeURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let standard = values.volumeAvailableCapacity, standard > 0 {
                return Int64(standard)
            }
        }
        return 0
    }

    /// Ensures the device has at least `requiredBytes` plus safety margin before heavy I/O.
    public func ensureDiskSpace(requiredBytes: Int64, safetyMarginBytes: Int64 = 256 * 1024 * 1024) throws {
        let totalNeeded = max(0, requiredBytes) + max(0, safetyMarginBytes)
        let available = availableDiskSpaceBytes()
        if available > 0 && available < totalNeeded {
            throw TGDriveError.insufficientDiskSpace(requiredBytes: totalNeeded, availableBytes: available)
        }
    }

    public func applyFileProtection(to url: URL) {
        var mutableURL = url
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(resourceValues)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }

    private func ensureProtectedDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
            ])
        }
        applyFileProtection(to: url)
    }

    private func sanitizeAccountKey(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned)
        return result.isEmpty ? "default" : result
    }
}

/// Safely shreds sensitive small files/headers before unlinking and cleanly removes directories.
public enum SecureFileDeleter {
    private static let maxOverwriteBytes: Int64 = 4 * 1024 * 1024 // Overwrite up to 4 MiB header/key material

    public static func delete(at url: URL) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return }

        if isDir.boolValue {
            if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
                for case let child as URL in enumerator {
                    overwriteHeaderIfRegularFile(child)
                }
            }
            try? fm.removeItem(at: url)
        } else {
            overwriteHeaderIfRegularFile(url)
            try? fm.removeItem(at: url)
        }
    }

    private static func overwriteHeaderIfRegularFile(_ url: URL) {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let fileSize = values.fileSize, fileSize > 0 else {
            return
        }
        let bytesToWipe = Int(min(Int64(fileSize), maxOverwriteBytes))
        guard bytesToWipe > 0, let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: 0)
            let zeroChunk = Data(count: min(bytesToWipe, 65536))
            var remaining = bytesToWipe
            while remaining > 0 {
                let toWrite = min(remaining, zeroChunk.count)
                if toWrite == zeroChunk.count {
                    try handle.write(contentsOf: zeroChunk)
                } else {
                    try handle.write(contentsOf: zeroChunk.prefix(toWrite))
                }
                remaining -= toWrite
            }
            try handle.synchronize()
        } catch {
            // Best-effort overwrite before unlink
        }
    }
}
