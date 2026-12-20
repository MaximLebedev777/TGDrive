import CryptoKit
import Foundation
import Security
import TGDriveModels

/// Native Swift port of Flowseal/tg-ws-proxy's MTProto obfuscated2 handshake,
/// DC extraction, relay init generation, re-encryption context, and MsgSplitter.
public enum MTProtoObfuscated2 {
    public static let handshakeLength = 64
    public static let skipLength = 8
    public static let prekeyLength = 32
    public static let ivLength = 16
    public static let protoTagOffset = 56
    public static let dcIndexOffset = 60

    public static let protoTagAbridged = Data([0xEF, 0xEF, 0xEF, 0xEF])
    public static let protoTagIntermediate = Data([0xEE, 0xEE, 0xEE, 0xEE])
    public static let protoTagPaddedIntermediate = Data([0xDD, 0xDD, 0xDD, 0xDD])

    public enum TransportProtocol: UInt32, Sendable, Equatable {
        case abridged = 0xEFEF_EFEF
        case intermediate = 0xEEEE_EEEE
        case paddedIntermediate = 0xDDDD_DDDD

        public var tagBytes: Data {
            switch self {
            case .abridged: return MTProtoObfuscated2.protoTagAbridged
            case .intermediate: return MTProtoObfuscated2.protoTagIntermediate
            case .paddedIntermediate: return MTProtoObfuscated2.protoTagPaddedIntermediate
            }
        }
    }

    public struct ParsedClientHandshake: Sendable, Equatable {
        public let dcId: Int
        public let isMedia: Bool
        public let isTestDC: Bool
        public let transportProtocol: TransportProtocol
        public let clientDecPrekeyAndIV: Data // 48 bytes
    }

    public struct ReencryptContext: Sendable {
        public let clientDecrypt: AESCTRStream
        public let clientEncrypt: AESCTRStream
        public let telegramEncrypt: AESCTRStream
        public let telegramDecrypt: AESCTRStream
    }

    private static let reservedFirstByte: UInt8 = 0xEF
    private static let reservedStarts: Set<Data> = [
        Data([0x48, 0x45, 0x41, 0x44]), // HEAD
        Data([0x50, 0x4F, 0x53, 0x54]), // POST
        Data([0x47, 0x45, 0x54, 0x20]), // GET
        Data([0x4F, 0x50, 0x54, 0x49]), // OPTI
        Data([0xEE, 0xEE, 0xEE, 0xEE]),
        Data([0xDD, 0xDD, 0xDD, 0xDD]),
        Data([0x16, 0x03, 0x01, 0x02])
    ]
    private static let reservedContinue = Data([0x00, 0x00, 0x00, 0x00])

    /// Validates a 64-byte MTProto proxy client handshake using the configured 16-byte proxy secret.
    /// Supports plain 16-byte secret and `dd`-prefixed (17-byte) padded-intermediate secrets.
    public static func parseClientHandshake(
        handshake: Data,
        secret: Data,
        forceTestDC: Bool = false
    ) -> ParsedClientHandshake? {
        guard handshake.count == handshakeLength else { return nil }
        let rawSecret: Data
        if secret.count == 17 && secret[secret.startIndex] == 0xDD {
            rawSecret = Data(secret.dropFirst())
        } else if secret.count == 16 {
            rawSecret = secret
        } else {
            return nil
        }

        let decPrekeyAndIV = Data(handshake[skipLength..<(skipLength + prekeyLength + ivLength)])
        let decPrekey = Data(decPrekeyAndIV[0..<prekeyLength])
        let decIV = Data(decPrekeyAndIV[prekeyLength..<(prekeyLength + ivLength)])

        var keyMaterial = Data(capacity: prekeyLength + rawSecret.count)
        keyMaterial.append(decPrekey)
        keyMaterial.append(rawSecret)
        let decKey = Data(SHA256.hash(data: keyMaterial))

        guard let decryptor = try? AESCTRStream(key: decKey, iv: decIV),
              let decrypted = try? decryptor.update(handshake),
              decrypted.count == handshakeLength else {
            return nil
        }

        let protoTag = Data(decrypted[protoTagOffset..<(protoTagOffset + 4)])
        let proto: TransportProtocol
        if protoTag == protoTagAbridged {
            proto = .abridged
        } else if protoTag == protoTagIntermediate {
            proto = .intermediate
        } else if protoTag == protoTagPaddedIntermediate {
            proto = .paddedIntermediate
        } else {
            return nil
        }

        let low = UInt16(decrypted[dcIndexOffset])
        let high = UInt16(decrypted[dcIndexOffset + 1])
        let signedDC = Int16(bitPattern: low | (high << 8))

        let rawDC = abs(Int(signedDC))
        let isMedia = signedDC < 0
        let isTest = forceTestDC || rawDC >= 10_000
        let normalizedDC = rawDC >= 10_000 ? rawDC - 10_000 : rawDC

        guard normalizedDC >= 1 && normalizedDC <= 255 else {
            return nil
        }

        return ParsedClientHandshake(
            dcId: normalizedDC,
            isMedia: isMedia,
            isTestDC: isTest,
            transportProtocol: proto,
            clientDecPrekeyAndIV: decPrekeyAndIV
        )
    }

    /// Generates a fresh 64-byte standard client obfuscated2 handshake (without proxy secret)
    /// to send as the first binary WebSocket frame to Telegram's WebSocket DC endpoint.
    public static func generateRelayInit(
        transportProtocol: TransportProtocol,
        dcId: Int,
        isMedia: Bool
    ) throws -> Data {
        var randomBytes = Data(count: handshakeLength)
        while true {
            let status = randomBytes.withUnsafeMutableBytes { ptr in
                SecRandomCopyBytes(kSecRandomDefault, handshakeLength, ptr.baseAddress!)
            }
            guard status == errSecSuccess else {
                throw TGDriveError.proxyStartFailed("SecRandomCopyBytes failed (\(status))")
            }
            if randomBytes[0] == reservedFirstByte { continue }
            if reservedStarts.contains(Data(randomBytes[0..<4])) { continue }
            if Data(randomBytes[4..<8]) == reservedContinue { continue }
            break
        }

        let encKey = Data(randomBytes[skipLength..<(skipLength + prekeyLength)])
        let encIV = Data(randomBytes[(skipLength + prekeyLength)..<(skipLength + prekeyLength + ivLength)])
        let encryptor = try AESCTRStream(key: encKey, iv: encIV)

        let dcIdxValue = Int16(clamping: isMedia ? -dcId : dcId)
        var dcLE = dcIdxValue.littleEndian
        var randTail = Data(count: 2)
        _ = randTail.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 2, $0.baseAddress!) }

        var tailPlain = Data(capacity: 8)
        tailPlain.append(transportProtocol.tagBytes)
        withUnsafeBytes(of: &dcLE) { tailPlain.append(contentsOf: $0) }
        tailPlain.append(randTail)

        let encryptedFull = try encryptor.update(randomBytes)
        var result = randomBytes
        for i in 0..<8 {
            let keystreamByte = encryptedFull[protoTagOffset + i] ^ randomBytes[protoTagOffset + i]
            result[protoTagOffset + i] = tailPlain[i] ^ keystreamByte
        }
        return result
    }

    /// Builds the 4-stream bidirectional AES-256-CTR re-encryption context exactly as in tg-ws-proxy.
    public static func buildReencryptContext(
        clientDecPrekeyAndIV: Data,
        secret: Data,
        relayInit: Data
    ) throws -> ReencryptContext {
        let rawSecret = (secret.count == 17 && secret[secret.startIndex] == 0xDD)
            ? Data(secret.dropFirst())
            : secret

        let cltDecPrekey = Data(clientDecPrekeyAndIV[0..<prekeyLength])
        let cltDecIV = Data(clientDecPrekeyAndIV[prekeyLength..<(prekeyLength + ivLength)])
        let cltDecKey = Data(SHA256.hash(data: cltDecPrekey + rawSecret))

        let cltEncPrekeyAndIV = Data(clientDecPrekeyAndIV.reversed())
        let cltEncKey = Data(SHA256.hash(data: Data(cltEncPrekeyAndIV[0..<prekeyLength]) + rawSecret))
        let cltEncIV = Data(cltEncPrekeyAndIV[prekeyLength..<(prekeyLength + ivLength)])

        let clientDecrypt = try AESCTRStream(key: cltDecKey, iv: cltDecIV)
        let clientEncrypt = try AESCTRStream(key: cltEncKey, iv: cltEncIV)
        // Fast-forward client decryptor past the 64-byte handshake
        _ = try clientDecrypt.update(Data(count: handshakeLength))

        let relayEncKey = Data(relayInit[skipLength..<(skipLength + prekeyLength)])
        let relayEncIV = Data(relayInit[(skipLength + prekeyLength)..<(skipLength + prekeyLength + ivLength)])
        let relayDecPrekeyAndIV = Data(relayInit[skipLength..<(skipLength + prekeyLength + ivLength)].reversed())
        let relayDecKey = Data(relayDecPrekeyAndIV[0..<prekeyLength])
        let relayDecIV = Data(relayDecPrekeyAndIV[prekeyLength..<(prekeyLength + ivLength)])

        let telegramEncrypt = try AESCTRStream(key: relayEncKey, iv: relayEncIV)
        let telegramDecrypt = try AESCTRStream(key: relayDecKey, iv: relayDecIV)
        // Fast-forward relay encryptor past the 64-byte relay init frame
        _ = try telegramEncrypt.update(Data(count: handshakeLength))

        return ReencryptContext(
            clientDecrypt: clientDecrypt,
            clientEncrypt: clientEncrypt,
            telegramEncrypt: telegramEncrypt,
            telegramDecrypt: telegramDecrypt
        )
    }

    /// Returns the official Telegram WebSocket domains for a given DC, matching tg-ws-proxy `utils.ws_domains`.
    public static func webSocketDomains(for dcId: Int, isMedia: Bool) -> [String] {
        let mappedDC = (dcId == 203) ? 2 : dcId
        if isMedia {
            return ["kws\(mappedDC)-1.web.telegram.org", "kws\(mappedDC).web.telegram.org"]
        }
        return ["kws\(mappedDC).web.telegram.org"]
    }

    public static func webSocketPath(isTestDC: Bool) -> String {
        isTestDC ? "/apiws_test" : "/apiws"
    }

    /// Generates a cryptographically secure 16-byte MTProto proxy secret (32 hex chars).
    public static func generateRandomSecretHex() throws -> String {
        var bytes = Data(count: 16)
        let status = bytes.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw TGDriveError.proxyStartFailed("Unable to generate proxy secret (\(status))")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func decodeHex(_ hex: String) -> Data? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count % 2 == 0 else { return nil }
        var data = Data(capacity: cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}

/// Splits continuous TCP cipher chunks into discrete MTProto transport packets so each
/// packet can be transmitted cleanly inside its own binary WebSocket frame (matching tg-ws-proxy MsgSplitter).
public final class MTProtoMessageSplitter: @unchecked Sendable {
    private let transportProtocol: MTProtoObfuscated2.TransportProtocol
    private var cipherBuffer = Data()
    private var plainBuffer = Data()
    private var disabled = false

    public init(transportProtocol: MTProtoObfuscated2.TransportProtocol) {
        self.transportProtocol = transportProtocol
    }

    public func split(cipherChunk: Data, plainChunk: Data) -> [Data] {
        guard !cipherChunk.isEmpty else { return [] }
        if disabled {
            return [cipherChunk]
        }

        cipherBuffer.append(cipherChunk)
        plainBuffer.append(plainChunk)

        var packets: [Data] = []
        var offset = 0
        let total = cipherBuffer.count

        while offset < total {
            guard let packetLen = nextPacketLength(offset: offset, available: total - offset) else {
                break
            }
            if packetLen <= 0 {
                packets.append(Data(cipherBuffer[offset..<total]))
                offset = total
                disabled = true
                break
            }
            packets.append(Data(cipherBuffer[offset..<(offset + packetLen)]))
            offset += packetLen
        }

        if offset > 0 {
            cipherBuffer.removeSubrange(0..<offset)
            plainBuffer.removeSubrange(0..<offset)
        }
        return packets
    }

    public func flush() -> [Data] {
        guard !cipherBuffer.isEmpty else { return [] }
        let tail = cipherBuffer
        cipherBuffer.removeAll(keepingCapacity: false)
        plainBuffer.removeAll(keepingCapacity: false)
        return [tail]
    }

    private func nextPacketLength(offset: Int, available: Int) -> Int? {
        guard available > 0 else { return nil }
        switch transportProtocol {
        case .abridged:
            let first = plainBuffer[plainBuffer.startIndex + offset]
            let headerLen: Int
            let payloadLen: Int
            if first == 0x7F || first == 0xFF {
                guard available >= 4 else { return nil }
                let b1 = Int(plainBuffer[plainBuffer.startIndex + offset + 1])
                let b2 = Int(plainBuffer[plainBuffer.startIndex + offset + 2])
                let b3 = Int(plainBuffer[plainBuffer.startIndex + offset + 3])
                payloadLen = (b1 | (b2 << 8) | (b3 << 16)) * 4
                headerLen = 4
            } else {
                payloadLen = Int(first & 0x7F) * 4
                headerLen = 1
            }
            guard payloadLen > 0 else { return 0 }
            let packetLen = headerLen + payloadLen
            return available >= packetLen ? packetLen : nil

        case .intermediate, .paddedIntermediate:
            guard available >= 4 else { return nil }
            let s = plainBuffer.startIndex + offset
            let raw = UInt32(plainBuffer[s])
                | (UInt32(plainBuffer[s + 1]) << 8)
                | (UInt32(plainBuffer[s + 2]) << 16)
                | (UInt32(plainBuffer[s + 3]) << 24)
            let payloadLen = Int(raw & 0x7FFF_FFFF)
            guard payloadLen > 0 else { return 0 }
            let packetLen = 4 + payloadLen
            return available >= packetLen ? packetLen : nil
        }
    }
}
