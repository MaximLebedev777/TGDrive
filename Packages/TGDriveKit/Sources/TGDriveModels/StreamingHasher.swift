import CryptoKit
import Foundation

/// Constant-memory streaming SHA-256 hasher suitable for multi-gigabyte video files.
public enum StreamingHasher {
    public static let defaultBufferSize = 1024 * 1024 // 1 MiB

    public static func sha256Hex(ofFileAt url: URL, bufferSize: Int = defaultBufferSize) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: bufferSize)
            }
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func fileSize(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        if let size = values.fileSize {
            return Int64(size)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if let num = attrs[.size] as? NSNumber {
            return num.int64Value
        }
        return 0
    }
}

public enum ByteFormatting {
    public static func string(from bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
