import CryptoKit
import Foundation
import StorageManager
import TGDriveModels

/// Represents one created volume of a split ZIP64 archive.
public struct ArchiveVolumePart: Sendable, Equatable {
    public let partIndex: Int
    public let fileURL: URL
    public let filename: String
    public let sizeBytes: Int64
    public let sha256: String

    public init(
        partIndex: Int,
        fileURL: URL,
        filename: String,
        sizeBytes: Int64,
        sha256: String
    ) {
        self.partIndex = partIndex
        self.fileURL = fileURL
        self.filename = filename
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
    }
}

public struct ArchiveSplitResult: Sendable {
    public let originalSHA256: String
    public let originalSize: Int64
    public let originalCRC32: UInt32
    public let entryFilename: String
    public let totalArchiveBytes: Int64
    public let parts: [ArchiveVolumePart]
}

/// Streaming ZIP64 (Store / method 0) archiver and multi-volume splitter/extractor.
///
/// Designed specifically for huge iOS videos (multi-GB 4K MOV/MP4/HEVC):
/// - Constant O(1) memory (~1 MiB buffer) regardless of video size.
/// - No lossy re-encoding and no CPU-wasting DEFLATE on already compressed video codecs.
/// - Full PKWARE ZIP64 support (>4 GiB entries and archives).
/// - Splits seamlessly into ~1 GiB volumes (`<uuid>.zip.001`, `.002`, ...) while computing
///   SHA-256 of every volume on the fly.
/// - Restores directly across ordered volume files via streaming virtual reader without
///   needing an intermediate full concatenated copy on disk.
/// - Strictly blocks path traversal (`..`, absolute paths, drive letters, NUL bytes).
public enum ZIP64StreamArchiver {
    /// Default volume split size: 1 GiB (1,073,741,824 bytes).
    public static let defaultVolumeSizeBytes: Int64 = 1_073_741_824
    public static let streamBufferSize = 1024 * 1024 // 1 MiB

    private static let sigLocalFileHeader: UInt32 = 0x0403_4B50
    private static let sigCentralDirHeader: UInt32 = 0x0201_4B50
    private static let sigZIP64EOCD: UInt32 = 0x0606_4B50
    private static let sigZIP64EOCDLocator: UInt32 = 0x0706_4B50
    private static let sigEOCD: UInt32 = 0x0605_4B50
    private static let zip64ExtraID: UInt16 = 0x0001

    /// Archives `sourceFileURL` into a standard ZIP64 Store archive split into volumes <= `volumeSizeBytes`.
    public static func archiveAndSplit(
        sourceFileURL: URL,
        entryFilename: String,
        itemUUID: String,
        outputDirectory: URL,
        volumeSizeBytes: Int64 = defaultVolumeSizeBytes,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) throws -> ArchiveSplitResult {
        guard volumeSizeBytes >= 64 * 1024 else {
            throw TGDriveError.archiveCorrupted("Volume size must be at least 64 KiB")
        }

        let safeEntryName = try sanitizeEntryFilename(entryFilename)
        let entryNameData = Data(safeEntryName.utf8)

        // Pass 1: Single constant-memory scan to compute exact size, original SHA-256, and IEEE CRC-32.
        let (fileSize, originalSHA256, crc32) = try scanFileMetrics(at: sourceFileURL)
        let uSize = UInt64(max(0, fileSize))

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let writer = try VolumeSplittingWriter(
            baseName: "\(itemUUID).zip",
            outputDirectory: outputDirectory,
            maxVolumeBytes: volumeSizeBytes
        )

        do {
            // 1. Write Local File Header with ZIP64 Extra Field
            let localHeaderOffset = writer.totalBytesWritten
            let localHeader = buildLocalFileHeader(
                entryNameData: entryNameData,
                crc32: crc32,
                size: uSize
            )
            try writer.write(localHeader)

            // 2. Stream exact source bytes without re-encoding or loading into RAM
            let reader = try FileHandle(forReadingFrom: sourceFileURL)
            defer { try? reader.close() }

            var streamed: Int64 = 0
            while streamed < fileSize {
                try Task.checkCancellation()
                let chunk: Data? = try autoreleasepool {
                    try reader.read(upToCount: streamBufferSize)
                }
                guard let data = chunk, !data.isEmpty else { break }
                try writer.write(data)
                streamed += Int64(data.count)
                progress?(streamed, fileSize)
            }
            guard streamed == fileSize else {
                throw TGDriveError.archiveCorrupted("Source file changed size during archiving")
            }

            // 3. Write Central Directory File Header with ZIP64 Extra Field
            let centralDirOffset = writer.totalBytesWritten
            let centralDirHeader = buildCentralDirectoryHeader(
                entryNameData: entryNameData,
                crc32: crc32,
                size: uSize,
                localHeaderOffset: UInt64(localHeaderOffset)
            )
            try writer.write(centralDirHeader)
            let centralDirSize = UInt64(centralDirHeader.count)

            // 4. Write ZIP64 EOCD Record
            let zip64EOCDOffset = writer.totalBytesWritten
            let zip64EOCD = buildZIP64EOCD(
                centralDirSize: centralDirSize,
                centralDirOffset: UInt64(centralDirOffset)
            )
            try writer.write(zip64EOCD)

            // 5. Write ZIP64 EOCD Locator
            let zip64Locator = buildZIP64EOCDLocator(zip64EOCDOffset: UInt64(zip64EOCDOffset))
            try writer.write(zip64Locator)

            // 6. Write Classic EOCD Record
            let eocd = buildClassicEOCD(
                centralDirSize: centralDirSize,
                centralDirOffset: UInt64(centralDirOffset)
            )
            try writer.write(eocd)

            let parts = try writer.finish()
            return ArchiveSplitResult(
                originalSHA256: originalSHA256,
                originalSize: fileSize,
                originalCRC32: crc32,
                entryFilename: safeEntryName,
                totalArchiveBytes: writer.totalBytesWritten,
                parts: parts
            )
        } catch {
            writer.abortAndCleanup()
            throw error
        }
    }

    /// Streams across ordered volume URLs (`part 1 ... part N`), validates ZIP64 headers,
    /// enforces strict path traversal protection, verifies CRC-32 and returns extracted file URL + SHA-256.
    public static func extractFromVolumes(
        volumeURLs: [URL],
        destinationDirectory: URL,
        expectedOriginalSHA256: String? = nil,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) throws -> (extractedURL: URL, extractedSHA256: String, extractedSize: Int64) {
        guard !volumeURLs.isEmpty else {
            throw TGDriveError.archiveCorrupted("No archive volume parts provided")
        }

        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let reader = try MultiVolumeReader(volumeURLs: volumeURLs)
        defer { reader.close() }

        // Read 30-byte Local File Header
        let fixedHeader = try reader.readExact(count: 30)
        guard readUInt32LE(fixedHeader, at: 0) == sigLocalFileHeader else {
            throw TGDriveError.archiveCorrupted("Missing ZIP local file header signature")
        }

        let method = readUInt16LE(fixedHeader, at: 8)
        guard method == 0 else {
            throw TGDriveError.archiveCorrupted("Unsupported ZIP compression method \(method); expected Store (0)")
        }

        let expectedCRC32 = readUInt32LE(fixedHeader, at: 14)
        let compressed32 = readUInt32LE(fixedHeader, at: 18)
        let uncompressed32 = readUInt32LE(fixedHeader, at: 22)
        let nameLen = Int(readUInt16LE(fixedHeader, at: 26))
        let extraLen = Int(readUInt16LE(fixedHeader, at: 28))

        guard nameLen > 0 && nameLen <= 4096 else {
            throw TGDriveError.archiveCorrupted("Invalid ZIP entry filename length \(nameLen)")
        }

        let nameData = try reader.readExact(count: nameLen)
        guard let rawName = String(data: nameData, encoding: .utf8) else {
            throw TGDriveError.archiveCorrupted("Non-UTF8 ZIP entry filename")
        }

        // Strict Path Traversal defense
        let targetURL = try safeExtractionURL(entryName: rawName, destinationDirectory: destinationDirectory)

        let extraData = extraLen > 0 ? try reader.readExact(count: extraLen) : Data()

        var payloadSize: UInt64 = UInt64(uncompressed32)
        if uncompressed32 == 0xFFFF_FFFF || compressed32 == 0xFFFF_FFFF {
            guard let zip64Sizes = parseZIP64ExtraField(extraData) else {
                throw TGDriveError.archiveCorrupted("Missing ZIP64 extra field for large entry")
            }
            payloadSize = zip64Sizes.uncompressedSize
            guard zip64Sizes.compressedSize == zip64Sizes.uncompressedSize else {
                throw TGDriveError.archiveCorrupted("ZIP64 Store entry size mismatch")
            }
        } else {
            guard compressed32 == uncompressed32 else {
                throw TGDriveError.archiveCorrupted("ZIP Store entry size mismatch")
            }
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: targetURL.path) {
            try fm.removeItem(at: targetURL)
        }
        fm.createFile(atPath: targetURL.path, contents: nil, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ])

        do {
            let writer = try FileHandle(forWritingTo: targetURL)
            defer { try? writer.close() }

            var crc = StreamingCRC32()
            var sha = SHA256()
            var remaining = payloadSize
            var written: Int64 = 0
            let total = Int64(payloadSize)

            while remaining > 0 {
                try Task.checkCancellation()
                let toRead = Int(min(UInt64(streamBufferSize), remaining))
                let chunk: Data = try autoreleasepool {
                    try reader.readExact(count: toRead)
                }
                try writer.write(contentsOf: chunk)
                crc.update(data: chunk)
                sha.update(data: chunk)
                remaining -= UInt64(chunk.count)
                written += Int64(chunk.count)
                progress?(written, total)
            }

            try writer.synchronize()

            let actualCRC32 = crc.finalize()
            guard actualCRC32 == expectedCRC32 else {
                throw TGDriveError.archiveCorrupted(
                    String(format: "CRC-32 mismatch (expected %08x, actual %08x)", expectedCRC32, actualCRC32)
                )
            }

            let actualSHA256 = sha.finalize().map { String(format: "%02x", $0) }.joined()
            if let expectedOriginalSHA256,
               !expectedOriginalSHA256.isEmpty,
               actualSHA256.lowercased() != expectedOriginalSHA256.lowercased() {
                throw TGDriveError.integrityCheckFailed(
                    expected: expectedOriginalSHA256,
                    actual: actualSHA256
                )
            }

            return (targetURL, actualSHA256, written)
        } catch {
            SecureFileDeleter.delete(at: targetURL)
            throw error
        }
    }

    // MARK: - Path Traversal Protection

    public static func sanitizeEntryFilename(_ raw: String) throws -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        guard !base.isEmpty,
              base != ".",
              base != "..",
              !base.contains("/"),
              !base.contains("\\"),
              !base.contains("\0") else {
            throw TGDriveError.unsafeArchivePath(raw)
        }
        return base
    }

    public static func safeExtractionURL(entryName: String, destinationDirectory: URL) throws -> URL {
        // Reject absolute paths, Windows drive paths, null bytes, backslashes, or traversal segments
        if entryName.isEmpty
            || entryName.hasPrefix("/")
            || entryName.hasPrefix("\\")
            || entryName.contains("\0")
            || entryName.contains("\\")
            || entryName.contains(":") {
            throw TGDriveError.unsafeArchivePath(entryName)
        }

        let components = entryName.split(separator: "/", omittingEmptySubsequences: false)
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw TGDriveError.unsafeArchivePath(entryName)
            }
        }

        let canonicalDest = destinationDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = canonicalDest.appendingPathComponent(entryName, isDirectory: false).standardizedFileURL
        let destPrefix = canonicalDest.path.hasSuffix("/") ? canonicalDest.path : canonicalDest.path + "/"
        guard candidate.path.hasPrefix(destPrefix) else {
            throw TGDriveError.unsafeArchivePath(entryName)
        }
        return candidate
    }

    // MARK: - ZIP64 Structure Builders & Parsers

    private static func scanFileMetrics(at url: URL) throws -> (size: Int64, sha256: String, crc32: UInt32) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var crc = StreamingCRC32()
        var total: Int64 = 0

        while true {
            try Task.checkCancellation()
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: streamBufferSize)
            }
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
            crc.update(data: data)
            total += Int64(data.count)
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (total, digest, crc.finalize())
    }

    private static func buildLocalFileHeader(
        entryNameData: Data,
        crc32: UInt32,
        size: UInt64
    ) -> Data {
        var extra = Data(capacity: 20)
        appendUInt16LE(&extra, zip64ExtraID)
        appendUInt16LE(&extra, 16) // 8 + 8 bytes
        appendUInt64LE(&extra, size) // uncompressed
        appendUInt64LE(&extra, size) // compressed

        var header = Data(capacity: 30 + entryNameData.count + extra.count)
        appendUInt32LE(&header, sigLocalFileHeader)
        appendUInt16LE(&header, 45) // Version needed: 4.5 (ZIP64)
        appendUInt16LE(&header, 0x0800) // UTF-8 filename flag
        appendUInt16LE(&header, 0) // Method 0 = Store
        appendUInt16LE(&header, 0) // Mod time
        appendUInt16LE(&header, 0) // Mod date
        appendUInt32LE(&header, crc32)
        appendUInt32LE(&header, 0xFFFF_FFFF) // Deferred to ZIP64 extra
        appendUInt32LE(&header, 0xFFFF_FFFF) // Deferred to ZIP64 extra
        appendUInt16LE(&header, UInt16(entryNameData.count))
        appendUInt16LE(&header, UInt16(extra.count))
        header.append(entryNameData)
        header.append(extra)
        return header
    }

    private static func buildCentralDirectoryHeader(
        entryNameData: Data,
        crc32: UInt32,
        size: UInt64,
        localHeaderOffset: UInt64
    ) -> Data {
        var extra = Data(capacity: 28)
        appendUInt16LE(&extra, zip64ExtraID)
        appendUInt16LE(&extra, 24) // 8 + 8 + 8 bytes
        appendUInt64LE(&extra, size)
        appendUInt64LE(&extra, size)
        appendUInt64LE(&extra, localHeaderOffset)

        var header = Data(capacity: 46 + entryNameData.count + extra.count)
        appendUInt32LE(&header, sigCentralDirHeader)
        appendUInt16LE(&header, 45) // Version made by
        appendUInt16LE(&header, 45) // Version needed
        appendUInt16LE(&header, 0x0800) // UTF-8 flag
        appendUInt16LE(&header, 0) // Store
        appendUInt16LE(&header, 0) // Mod time
        appendUInt16LE(&header, 0) // Mod date
        appendUInt32LE(&header, crc32)
        appendUInt32LE(&header, 0xFFFF_FFFF)
        appendUInt32LE(&header, 0xFFFF_FFFF)
        appendUInt16LE(&header, UInt16(entryNameData.count))
        appendUInt16LE(&header, UInt16(extra.count))
        appendUInt16LE(&header, 0) // Comment length
        appendUInt16LE(&header, 0) // Disk number start
        appendUInt16LE(&header, 0) // Internal file attributes
        appendUInt32LE(&header, 0) // External file attributes
        appendUInt32LE(&header, 0xFFFF_FFFF) // Offset in ZIP64 extra
        header.append(entryNameData)
        header.append(extra)
        return header
    }

    private static func buildZIP64EOCD(centralDirSize: UInt64, centralDirOffset: UInt64) -> Data {
        var record = Data(capacity: 56)
        appendUInt32LE(&record, sigZIP64EOCD)
        appendUInt64LE(&record, 44) // Remaining bytes of ZIP64 EOCD record
        appendUInt16LE(&record, 45) // Version made by
        appendUInt16LE(&record, 45) // Version needed
        appendUInt32LE(&record, 0) // Disk number
        appendUInt32LE(&record, 0) // Disk with start of CD
        appendUInt64LE(&record, 1) // Entries on this disk
        appendUInt64LE(&record, 1) // Total entries
        appendUInt64LE(&record, centralDirSize)
        appendUInt64LE(&record, centralDirOffset)
        return record
    }

    private static func buildZIP64EOCDLocator(zip64EOCDOffset: UInt64) -> Data {
        var locator = Data(capacity: 20)
        appendUInt32LE(&locator, sigZIP64EOCDLocator)
        appendUInt32LE(&locator, 0) // Disk with ZIP64 EOCD
        appendUInt64LE(&locator, zip64EOCDOffset)
        appendUInt32LE(&locator, 1) // Total disks
        return locator
    }

    private static func buildClassicEOCD(centralDirSize: UInt64, centralDirOffset: UInt64) -> Data {
        var eocd = Data(capacity: 22)
        appendUInt32LE(&eocd, sigEOCD)
        appendUInt16LE(&eocd, 0) // Disk number
        appendUInt16LE(&eocd, 0) // Disk with start of CD
        appendUInt16LE(&eocd, 1) // Entries on disk
        appendUInt16LE(&eocd, 1) // Total entries
        appendUInt32LE(&eocd, centralDirSize >= UInt64(UInt32.max) ? UInt32.max : UInt32(centralDirSize))
        appendUInt32LE(&eocd, centralDirOffset >= UInt64(UInt32.max) ? UInt32.max : UInt32(centralDirOffset))
        appendUInt16LE(&eocd, 0) // Comment length
        return eocd
    }

    private static func parseZIP64ExtraField(_ extra: Data) -> (uncompressedSize: UInt64, compressedSize: UInt64)? {
        var pos = 0
        while pos + 4 <= extra.count {
            let headerId = readUInt16LE(extra, at: pos)
            let fieldSize = Int(readUInt16LE(extra, at: pos + 2))
            pos += 4
            guard pos + fieldSize <= extra.count else { break }
            if headerId == zip64ExtraID && fieldSize >= 16 {
                let uncompressed = readUInt64LE(extra, at: pos)
                let compressed = readUInt64LE(extra, at: pos + 8)
                return (uncompressed, compressed)
            }
            pos += fieldSize
        }
        return nil
    }

    // MARK: - Little Endian Helpers

    private static func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64LE(_ data: inout Data, _ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let s = data.startIndex + offset
        return UInt16(data[s]) | (UInt16(data[s + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let s = data.startIndex + offset
        return UInt32(data[s])
            | (UInt32(data[s + 1]) << 8)
            | (UInt32(data[s + 2]) << 16)
            | (UInt32(data[s + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(data, at: offset))
        let hi = UInt64(readUInt32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }
}

// MARK: - Streaming Volume Splitting Writer

private final class VolumeSplittingWriter {
    private let baseName: String
    private let outputDirectory: URL
    private let maxVolumeBytes: Int64

    private var currentPartIndex: Int = 0
    private var currentFileURL: URL?
    private var currentHandle: FileHandle?
    private var currentVolumeBytes: Int64 = 0
    private var currentHasher = SHA256()
    private var completedParts: [ArchiveVolumePart] = []

    private(set) var totalBytesWritten: Int64 = 0

    init(baseName: String, outputDirectory: URL, maxVolumeBytes: Int64) throws {
        self.baseName = baseName
        self.outputDirectory = outputDirectory
        self.maxVolumeBytes = maxVolumeBytes
        try openNextVolume()
    }

    func write(_ data: Data) throws {
        var remaining = data[...]
        while !remaining.isEmpty {
            let room = maxVolumeBytes - currentVolumeBytes
            if room <= 0 {
                try closeCurrentVolume()
                try openNextVolume()
            }
            let sliceLen = Int(min(Int64(remaining.count), maxVolumeBytes - currentVolumeBytes))
            let slice = Data(remaining.prefix(sliceLen))
            guard let handle = currentHandle else {
                throw TGDriveError.archiveCorrupted("Volume file handle unexpectedly closed")
            }
            try handle.write(contentsOf: slice)
            currentHasher.update(data: slice)
            currentVolumeBytes += Int64(slice.count)
            totalBytesWritten += Int64(slice.count)
            remaining = remaining.dropFirst(sliceLen)
        }
    }

    func finish() throws -> [ArchiveVolumePart] {
        try closeCurrentVolume()
        return completedParts
    }

    func abortAndCleanup() {
        try? currentHandle?.close()
        currentHandle = nil
        if let url = currentFileURL {
            SecureFileDeleter.delete(at: url)
        }
        for part in completedParts {
            SecureFileDeleter.delete(at: part.fileURL)
        }
        completedParts.removeAll()
    }

    private func openNextVolume() throws {
        currentPartIndex += 1
        let filename = String(format: "%@.%03d", baseName, currentPartIndex)
        let url = outputDirectory.appendingPathComponent(filename, isDirectory: false)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        fm.createFile(atPath: url.path, contents: nil, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ])
        currentHandle = try FileHandle(forWritingTo: url)
        currentFileURL = url
        currentVolumeBytes = 0
        currentHasher = SHA256()
    }

    private func closeCurrentVolume() throws {
        guard let handle = currentHandle, let url = currentFileURL else { return }
        try handle.synchronize()
        try handle.close()
        currentHandle = nil

        if currentVolumeBytes > 0 {
            let digest = currentHasher.finalize().map { String(format: "%02x", $0) }.joined()
            completedParts.append(ArchiveVolumePart(
                partIndex: currentPartIndex,
                fileURL: url,
                filename: url.lastPathComponent,
                sizeBytes: currentVolumeBytes,
                sha256: digest
            ))
        } else {
            try? FileManager.default.removeItem(at: url)
        }
        currentFileURL = nil
    }
}

// MARK: - Streaming Multi-Volume Reader

private final class MultiVolumeReader {
    private let volumeURLs: [URL]
    private var currentIndex: Int = 0
    private var currentHandle: FileHandle?

    init(volumeURLs: [URL]) throws {
        self.volumeURLs = volumeURLs
        try openVolume(at: 0)
    }

    func readExact(count: Int) throws -> Data {
        var result = Data()
        result.reserveCapacity(count)

        while result.count < count {
            guard let handle = currentHandle else {
                throw TGDriveError.archiveCorrupted("Unexpected end of multi-volume archive")
            }
            let needed = count - result.count
            let chunk = try handle.read(upToCount: needed)
            if let chunk, !chunk.isEmpty {
                result.append(chunk)
            } else {
                // Advance to next volume part
                try handle.close()
                currentHandle = nil
                currentIndex += 1
                if currentIndex < volumeURLs.count {
                    try openVolume(at: currentIndex)
                } else {
                    throw TGDriveError.archiveCorrupted("Archive truncated before expected byte count")
                }
            }
        }
        return result
    }

    func close() {
        try? currentHandle?.close()
        currentHandle = nil
    }

    private func openVolume(at index: Int) throws {
        currentHandle = try FileHandle(forReadingFrom: volumeURLs[index])
    }
}
