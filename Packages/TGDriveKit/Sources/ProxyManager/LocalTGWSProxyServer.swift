import Foundation
@preconcurrency import Network
import TGDriveModels

private final class NWListenerBox: @unchecked Sendable {
    let raw: NWListener
    init(_ raw: NWListener) { self.raw = raw }
}

private final class NWConnectionBox: @unchecked Sendable {
    let raw: NWConnection
    init(_ raw: NWConnection) { self.raw = raw }
}

/// In-process native iOS implementation of `Flowseal/tg-ws-proxy`.
///
/// Key architectural properties:
/// - Listens STRICTLY on loopback (`127.0.0.1`), never exposing a network socket externally.
/// - Does NOT use iOS VPN APIs, NEPacketTunnelProvider, or system-wide traffic routing.
/// - Routes ONLY TGDrive's own MTProto connections through TLS WebSockets (`wss://kws*.web.telegram.org/apiws`)
///   or an optional user-configured Cloudflare Worker WSS relay domain.
/// - Fail-closed: NEVER falls back silently to direct TCP when proxy mode is enabled.
public actor LocalTGWSProxyServer {
    public struct EndpointInfo: Sendable, Equatable {
        public let host: String
        public let port: UInt16
        public let secretHex: String
    }

    private var listenerBox: NWListenerBox?
    private let listenerQueue = DispatchQueue(label: "com.tgdrive.proxy.listener")
    private var secretHex: String
    private var secretBytes: Data
    private var customWorkerDomain: String = ""
    private var forceTestDC: Bool = false

    private var activePort: UInt16 = 0
    private var activeConnections: Int = 0
    private var bytesUp: Int64 = 0
    private var bytesDown: Int64 = 0
    private var connectionTasks: [UUID: Task<Void, Never>] = [:]
    private var stateContinuation: AsyncStream<ProxyRuntimeState>.Continuation?

    public nonisolated let stateStream: AsyncStream<ProxyRuntimeState>

    public init(secretHex: String? = nil) {
        let resolvedHex: String
        if let secretHex, MTProtoObfuscated2.decodeHex(secretHex)?.count == 16 {
            resolvedHex = secretHex
        } else {
            resolvedHex = (try? MTProtoObfuscated2.generateRandomSecretHex())
                ?? "0123456789abcdef0123456789abcdef"
        }
        self.secretHex = resolvedHex
        self.secretBytes = MTProtoObfuscated2.decodeHex(resolvedHex) ?? Data(repeating: 0x42, count: 16)

        var capturedContinuation: AsyncStream<ProxyRuntimeState>.Continuation?
        self.stateStream = AsyncStream { continuation in
            capturedContinuation = continuation
        }
        self.stateContinuation = capturedContinuation
        capturedContinuation?.yield(.disabled)
    }

    public func currentEndpoint() -> EndpointInfo? {
        guard listenerBox != nil, activePort > 0 else { return nil }
        return EndpointInfo(host: "127.0.0.1", port: activePort, secretHex: secretHex)
    }

    public func start(configuration: TGProxyConfiguration) async throws -> EndpointInfo {
        stop()

        self.customWorkerDomain = configuration.customWorkerDomain
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "wss://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.forceTestDC = configuration.useTestDC

        stateContinuation?.yield(.starting)

        do {
            let boundPort = try await startLoopbackListener(preferredPort: configuration.localPort)
            self.activePort = boundPort
            publishRunningState()
            TGLog.info("Proxy", "Local TGDrive WS proxy listening strictly on 127.0.0.1:\(boundPort)")
            return EndpointInfo(host: "127.0.0.1", port: boundPort, secretHex: secretHex)
        } catch {
            // If preferred port is already busy on loopback, retry once with an ephemeral loopback port
            if configuration.localPort != 0 {
                do {
                    let ephemeralPort = try await startLoopbackListener(preferredPort: 0)
                    self.activePort = ephemeralPort
                    publishRunningState()
                    TGLog.info("Proxy", "Local TGDrive WS proxy listening on fallback loopback port 127.0.0.1:\(ephemeralPort)")
                    return EndpointInfo(host: "127.0.0.1", port: ephemeralPort, secretHex: secretHex)
                } catch {
                    let message = error.localizedDescription
                    stateContinuation?.yield(.failed(message))
                    throw TGDriveError.proxyStartFailed(message)
                }
            }
            let message = error.localizedDescription
            stateContinuation?.yield(.failed(message))
            throw TGDriveError.proxyStartFailed(message)
        }
    }

    public func stop() {
        for (_, task) in connectionTasks {
            task.cancel()
        }
        connectionTasks.removeAll()
        listenerBox?.raw.cancel()
        listenerBox = nil
        activePort = 0
        activeConnections = 0
        stateContinuation?.yield(.disabled)
    }

    public func currentRuntimeState() -> ProxyRuntimeState {
        guard listenerBox != nil, activePort > 0 else { return .disabled }
        return .running(
            host: "127.0.0.1",
            port: activePort,
            activeConnections: activeConnections,
            bytesUp: bytesUp,
            bytesDown: bytesDown
        )
    }

    // MARK: - Loopback NWListener Setup

    private func startLoopbackListener(preferredPort: UInt16) async throws -> UInt16 {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        // Strictly bind local endpoint to 127.0.0.1 loopback only
        let portSpec: NWEndpoint.Port = preferredPort == 0
            ? .any
            : (NWEndpoint.Port(rawValue: preferredPort) ?? .any)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: portSpec)

        let newListener = try NWListener(using: params)
        let boxedListener = NWListenerBox(newListener)
        self.listenerBox = boxedListener

        newListener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            let connBox = NWConnectionBox(connection)
            Task {
                await self.handleIncomingClient(connBox)
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            let resumed = ListenerResumeGuard()
            boxedListener.raw.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let actualPort = boxedListener.raw.port?.rawValue ?? preferredPort
                    if resumed.tryResume() {
                        continuation.resume(returning: actualPort)
                    }
                case .failed(let error):
                    if resumed.tryResume() {
                        continuation.resume(throwing: error)
                    } else if let self {
                        Task { await self.handleListenerFailure(error.localizedDescription) }
                    }
                case .cancelled:
                    if resumed.tryResume() {
                        continuation.resume(throwing: TGDriveError.cancelled)
                    }
                default:
                    break
                }
            }
            boxedListener.raw.start(queue: listenerQueue)
        }
    }

    private func handleListenerFailure(_ message: String) {
        listenerBox?.raw.cancel()
        listenerBox = nil
        activePort = 0
        stateContinuation?.yield(.failed(message))
    }

    // MARK: - Per-Connection MTProto -> WebSocket Tunnel

    private func handleIncomingClient(_ connBox: NWConnectionBox) {
        let id = UUID()
        let currentSecret = self.secretBytes
        let workerDomain = self.customWorkerDomain
        let testDCFlag = self.forceTestDC

        activeConnections += 1
        publishRunningState()

        let task = Task { [weak self] in
            defer {
                connBox.raw.cancel()
                if let self {
                    Task { await self.connectionEnded(id: id) }
                }
            }

            let connQueue = DispatchQueue(label: "com.tgdrive.proxy.client.\(id.uuidString)")
            connBox.raw.start(queue: connQueue)

            do {
                let handshake = try await Self.readExactFromClient(connBox, count: MTProtoObfuscated2.handshakeLength)
                guard let parsed = MTProtoObfuscated2.parseClientHandshake(
                    handshake: handshake,
                    secret: currentSecret,
                    forceTestDC: testDCFlag
                ) else {
                    TGLog.warning("Proxy", "Rejected invalid MTProto handshake on loopback listener.")
                    return
                }

                let relayInit = try MTProtoObfuscated2.generateRelayInit(
                    transportProtocol: parsed.transportProtocol,
                    dcId: parsed.dcId,
                    isMedia: parsed.isMedia
                )
                let crypto = try MTProtoObfuscated2.buildReencryptContext(
                    clientDecPrekeyAndIV: parsed.clientDecPrekeyAndIV,
                    secret: currentSecret,
                    relayInit: relayInit
                )

                // Connect upstream exclusively via WSS (NO silent direct TCP fallback!)
                let ws = try await Self.connectUpstreamWebSocket(
                    dcId: parsed.dcId,
                    isMedia: parsed.isMedia,
                    isTestDC: parsed.isTestDC,
                    customWorkerDomain: workerDomain
                )
                defer { ws.close() }

                // Send 64-byte obfuscated2 relay init as the initial binary WS frame
                try await ws.sendBinary(relayInit)

                let splitter = MTProtoMessageSplitter(transportProtocol: parsed.transportProtocol)

                // Bidirectional streaming pump (client TCP <-> upstream Telegram WSS)
                let serverRef = self
                try await withThrowingTaskGroup(of: Void.self) { group in
                    // Uplink: TDLib local TCP -> decrypt(secret) -> encrypt(relay) -> split -> WSS binary frame
                    group.addTask {
                        while !Task.isCancelled {
                            let chunk = try await Self.readChunkFromClient(connBox)
                            if chunk.isEmpty {
                                for tail in splitter.flush() {
                                    try await ws.sendBinary(tail)
                                }
                                break
                            }
                            let plain = try crypto.clientDecrypt.update(chunk)
                            let reencrypted = try crypto.telegramEncrypt.update(plain)
                            let frames = splitter.split(cipherChunk: reencrypted, plainChunk: plain)
                            for frame in frames {
                                try await ws.sendBinary(frame)
                            }
                            if let serverRef {
                                await serverRef.recordTraffic(up: Int64(chunk.count), down: 0)
                            }
                        }
                    }

                    // Downlink: Upstream Telegram WSS -> decrypt(relay) -> encrypt(secret) -> TDLib local TCP
                    group.addTask {
                        while !Task.isCancelled {
                            guard let wsData = try await ws.receiveBinary() else {
                                break
                            }
                            guard !wsData.isEmpty else { continue }
                            let plain = try crypto.telegramDecrypt.update(wsData)
                            let reencrypted = try crypto.clientEncrypt.update(plain)
                            try await Self.writeToClient(connBox, data: reencrypted)
                            if let serverRef {
                                await serverRef.recordTraffic(up: 0, down: Int64(wsData.count))
                            }
                        }
                    }

                    // Stop both directions as soon as either side closes or errors
                    _ = try await group.next()
                    group.cancelAll()
                }
            } catch is CancellationError {
                // Clean shutdown
            } catch {
                TGLog.warning("Proxy", "Proxy tunnel closed: \(error.localizedDescription)")
            }
        }
        connectionTasks[id] = task
    }

    private static func connectUpstreamWebSocket(
        dcId: Int,
        isMedia: Bool,
        isTestDC: Bool,
        customWorkerDomain: String
    ) async throws -> RawWebSocketClient {
        var candidates: [(host: String, hostHeader: String, path: String)] = []

        // 1. Optional user-specified Cloudflare Worker WSS relay (just like tg-ws-proxy --cfproxy-worker-domain)
        if !customWorkerDomain.isEmpty && !isTestDC {
            let workerPath = "/dc\(dcId)\(isMedia ? "_media" : "")"
            candidates.append((customWorkerDomain, customWorkerDomain, workerPath))
        }

        // 2. Official Telegram WebSocket DC endpoints (`kws{dc}-1.web.telegram.org`, `kws{dc}.web.telegram.org`)
        let path = MTProtoObfuscated2.webSocketPath(isTestDC: isTestDC)
        for domain in MTProtoObfuscated2.webSocketDomains(for: dcId, isMedia: isMedia) {
            candidates.append((domain, domain, path))
        }

        var lastError: Swift.Error = TGDriveError.proxyRequiredButUnavailable("No WebSocket endpoint candidates")
        for candidate in candidates {
            do {
                return try await RawWebSocketClient.connect(
                    host: candidate.host,
                    hostHeader: candidate.hostHeader,
                    port: 443,
                    path: candidate.path,
                    timeoutSeconds: 10.0
                )
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func recordTraffic(up: Int64, down: Int64) {
        bytesUp += up
        bytesDown += down
        publishRunningState()
    }

    private func connectionEnded(id: UUID) {
        connectionTasks.removeValue(forKey: id)
        activeConnections = max(0, activeConnections - 1)
        if listenerBox != nil && activePort > 0 {
            publishRunningState()
        }
    }

    private func publishRunningState() {
        stateContinuation?.yield(.running(
            host: "127.0.0.1",
            port: activePort,
            activeConnections: activeConnections,
            bytesUp: bytesUp,
            bytesDown: bytesDown
        ))
    }

    // MARK: - Local Loopback NWConnection Async Helpers

    private static func readExactFromClient(_ connBox: NWConnectionBox, count: Int) async throws -> Data {
        var buffer = Data()
        buffer.reserveCapacity(count)
        while buffer.count < count {
            let remaining = count - buffer.count
            let chunk = try await readChunkFromClient(connBox, maxLength: remaining)
            guard !chunk.isEmpty else {
                throw TGDriveError.proxyRequiredButUnavailable("Local client closed before handshake completed")
            }
            buffer.append(chunk)
        }
        return buffer
    }

    private static func readChunkFromClient(_ connBox: NWConnectionBox, maxLength: Int = 65_536) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connBox.raw.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, isComplete, error in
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

    private static func writeToClient(_ connBox: NWConnectionBox, data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Swift.Error>) in
            connBox.raw.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }
}

private final class ListenerResumeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func tryResume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if resumed { return false }
        resumed = true
        return true
    }
}
