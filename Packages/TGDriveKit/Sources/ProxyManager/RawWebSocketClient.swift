import CryptoKit
import Foundation
@preconcurrency import Network
import Security
import TGDriveModels

/// Minimal RFC 6455 binary WebSocket client over Network.framework TLS (`NWConnection`),
/// mirroring Flowseal/tg-ws-proxy's `RawWebSocket` for connecting to Telegram `kws*.web.telegram.org/apiws`.
public final class RawWebSocketClient: @unchecked Sendable {
    private static let opContinuation: UInt8 = 0x0
    private static let opText: UInt8 = 0x1
    private static let opBinary: UInt8 = 0x2
    private static let opClose: UInt8 = 0x8
    private static let opPing: UInt8 = 0x9
    private static let opPong: UInt8 = 0xA
    private static let maxFrameBytes = 16 * 1024 * 1024

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var readBuffer = Data()
    private var isClosed = false
    private let stateLock = NSLock()

    private init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public static func connect(
        host: String,
        hostHeader: String? = nil,
        port: UInt16 = 443,
        path: String = "/apiws",
        timeoutSeconds: TimeInterval = 10.0
    ) async throws -> RawWebSocketClient {
        let queue = DispatchQueue(label: "com.tgdrive.proxy.ws.\(UUID().uuidString)")
        let tlsOptions = NWProtocolTLS.Options()
        let sniHost = hostHeader ?? host
        sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, sniHost)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = max(3, Int(timeoutSeconds))

        let parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw TGDriveError.proxyRequiredButUnavailable("Invalid WebSocket port \(port)")
        }

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        let client = RawWebSocketClient(connection: conn, queue: queue)

        do {
            try await client.awaitReady(timeoutSeconds: timeoutSeconds)
            try await client.performUpgradeHandshake(hostHeader: sniHost, path: path)
            return client
        } catch {
            client.close()
            throw error
        }
    }

    public func sendBinary(_ payload: Data) async throws {
        let frame = Self.buildFrame(opcode: Self.opBinary, payload: payload, masked: true)
        try await sendRaw(frame)
    }

    public func receiveBinary() async throws -> Data? {
        var fragmented = Data()
        while !closedFlag {
            let (opcode, payload, isFinal) = try await readFrame()
            switch opcode {
            case Self.opClose:
                close()
                return nil
            case Self.opPing:
                let pong = Self.buildFrame(opcode: Self.opPong, payload: payload, masked: true)
                try? await sendRaw(pong)
                continue
            case Self.opPong:
                continue
            case Self.opBinary, Self.opText, Self.opContinuation:
                if isFinal && fragmented.isEmpty {
                    return payload
                }
                fragmented.append(payload)
                if fragmented.count > Self.maxFrameBytes {
                    throw TGDriveError.proxyRequiredButUnavailable("WebSocket message exceeded 16 MiB limit")
                }
                if isFinal {
                    let message = fragmented
                    fragmented.removeAll(keepingCapacity: false)
                    return message
                }
            default:
                continue
            }
        }
        return nil
    }

    public func close() {
        stateLock.lock()
        let alreadyClosed = isClosed
        isClosed = true
        stateLock.unlock()
        if !alreadyClosed {
            connection.cancel()
        }
    }

    private var closedFlag: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isClosed
    }

    // MARK: - Handshake

    private func awaitReady(timeoutSeconds: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Swift.Error>) in
            let resumed = LockedFlag()

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler { [weak self] in
                if resumed.trySet() {
                    self?.connection.cancel()
                    continuation.resume(throwing: TGDriveError.proxyRequiredButUnavailable("Тайм-аут подключения к WebSocket"))
                }
            }
            timer.resume()

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.trySet() {
                        timer.cancel()
                        continuation.resume()
                    }
                case .failed(let error):
                    if resumed.trySet() {
                        timer.cancel()
                        continuation.resume(throwing: TGDriveError.proxyRequiredButUnavailable(error.localizedDescription))
                    }
                case .cancelled:
                    if resumed.trySet() {
                        timer.cancel()
                        continuation.resume(throwing: TGDriveError.cancelled)
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func performUpgradeHandshake(hostHeader: String, path: String) async throws {
        var keyBytes = Data(count: 16)
        _ = keyBytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        let wsKey = keyBytes.base64EncodedString()

        let request =
            "GET \(path) HTTP/1.1\r\n" +
            "Host: \(hostHeader)\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Origin: https://web.telegram.org\r\n" +
            "Sec-WebSocket-Key: \(wsKey)\r\n" +
            "Sec-WebSocket-Version: 13\r\n" +
            "Sec-WebSocket-Protocol: binary\r\n" +
            "\r\n"

        try await sendRaw(Data(request.utf8))

        // Read HTTP headers until \r\n\r\n
        let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        while true {
            if let range = readBuffer.range(of: terminator) {
                let headerData = Data(readBuffer[..<range.lowerBound])
                readBuffer.removeSubrange(..<range.upperBound)
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    throw TGDriveError.proxyRequiredButUnavailable("Invalid WebSocket HTTP response")
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let statusLine = lines.first, statusLine.contains(" 101") else {
                    throw TGDriveError.proxyRequiredButUnavailable("WebSocket upgrade rejected: \(lines.first ?? "unknown")")
                }

                // Verify RFC 6455 Sec-WebSocket-Accept
                let acceptSeed = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                let expectedAccept = Data(Insecure.SHA1.hash(data: Data(acceptSeed.utf8))).base64EncodedString()
                let receivedAccept = lines
                    .compactMap { line -> String? in
                        let parts = line.split(separator: ":", maxSplits: 1)
                        guard parts.count == 2,
                              parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "sec-websocket-accept" else {
                            return nil
                        }
                        return parts[1].trimmingCharacters(in: .whitespaces)
                    }
                    .first

                if let receivedAccept, receivedAccept != expectedAccept {
                    throw TGDriveError.proxyRequiredButUnavailable("WebSocket Sec-WebSocket-Accept mismatch")
                }
                return
            }

            if readBuffer.count > 16_384 {
                throw TGDriveError.proxyRequiredButUnavailable("WebSocket HTTP response header too large")
            }

            let chunk = try await receiveChunk()
            guard !chunk.isEmpty else {
                throw TGDriveError.proxyRequiredButUnavailable("WebSocket upstream closed during handshake")
            }
            readBuffer.append(chunk)
        }
    }

    // MARK: - RFC 6455 Frame Codec

    public static func buildFrame(opcode: UInt8, payload: Data, masked: Bool) -> Data {
        let len = payload.count
        let firstByte: UInt8 = 0x80 | (opcode & 0x0F)
        let maskBit: UInt8 = masked ? 0x80 : 0x00

        var frame = Data(capacity: 14 + len)
        frame.append(firstByte)

        if len < 126 {
            frame.append(maskBit | UInt8(len))
        } else if len <= Int(UInt16.max) {
            frame.append(maskBit | 126)
            var u16 = UInt16(len).bigEndian
            withUnsafeBytes(of: &u16) { frame.append(contentsOf: $0) }
        } else {
            frame.append(maskBit | 127)
            var u64 = UInt64(len).bigEndian
            withUnsafeBytes(of: &u64) { frame.append(contentsOf: $0) }
        }

        if masked {
            var maskKey = [UInt8](repeating: 0, count: 4)
            _ = SecRandomCopyBytes(kSecRandomDefault, 4, &maskKey)
            frame.append(contentsOf: maskKey)
            if !payload.isEmpty {
                var maskedBytes = [UInt8](payload)
                for i in 0..<maskedBytes.count {
                    maskedBytes[i] ^= maskKey[i & 3]
                }
                frame.append(contentsOf: maskedBytes)
            }
        } else {
            frame.append(payload)
        }
        return frame
    }

    private func readFrame() async throws -> (opcode: UInt8, payload: Data, isFinal: Bool) {
        let hdr = try await readExact(count: 2)
        let isFinal = (hdr[0] & 0x80) != 0
        let opcode = hdr[0] & 0x0F
        let isMasked = (hdr[1] & 0x80) != 0
        var length = Int(hdr[1] & 0x7F)

        if length == 126 {
            let ext = try await readExact(count: 2)
            length = (Int(ext[0]) << 8) | Int(ext[1])
        } else if length == 127 {
            let ext = try await readExact(count: 8)
            var val: UInt64 = 0
            for i in 0..<8 {
                val = (val << 8) | UInt64(ext[i])
            }
            guard val <= UInt64(Self.maxFrameBytes) else {
                throw TGDriveError.proxyRequiredButUnavailable("Oversized WebSocket frame \(val)")
            }
            length = Int(val)
        }

        guard length <= Self.maxFrameBytes else {
            throw TGDriveError.proxyRequiredButUnavailable("Oversized WebSocket frame \(length)")
        }

        var maskKey: [UInt8]?
        if isMasked {
            let m = try await readExact(count: 4)
            maskKey = Array(m)
        }

        var payload = length > 0 ? try await readExact(count: length) : Data()
        if let maskKey, !payload.isEmpty {
            var bytes = [UInt8](payload)
            for i in 0..<bytes.count {
                bytes[i] ^= maskKey[i & 3]
            }
            payload = Data(bytes)
        }
        return (opcode, payload, isFinal)
    }

    private func readExact(count: Int) async throws -> Data {
        while readBuffer.count < count {
            let chunk = try await receiveChunk()
            guard !chunk.isEmpty else {
                throw TGDriveError.proxyRequiredButUnavailable("WebSocket stream closed unexpectedly")
            }
            readBuffer.append(chunk)
        }
        let slice = Data(readBuffer.prefix(count))
        readBuffer.removeSubrange(0..<count)
        return slice
    }

    private func sendRaw(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Swift.Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func receiveChunk() async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Swift.Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(returning: Data())
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false

    func trySet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if set { return false }
        set = true
        return true
    }
}
