import Foundation

/// Pure-Swift IEEE 802.3 CRC-32 implementation (ZIP standard polynomial 0xEDB88320).
/// Streaming O(1) memory, zero external C module dependency.
public struct StreamingCRC32: Sendable {
    private static let table: [UInt32] = {
        (0..<256).map { index -> UInt32 in
            var c = UInt32(index)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB88320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            return c
        }
    }()

    private var crc: UInt32 = 0xFFFF_FFFF

    public init() {}

    public mutating func update(data: Data) {
        let lut = Self.table
        var current = crc
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            for i in 0..<count {
                let idx = Int((current ^ UInt32(ptr[i])) & 0xFF)
                current = lut[idx] ^ (current >> 8)
            }
        }
        crc = current
    }

    public func finalize() -> UInt32 {
        crc ^ 0xFFFF_FFFF
    }
}
