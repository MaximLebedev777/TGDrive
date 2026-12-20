import Combine
import Foundation
import TGDriveModels

/// Observable coordinator for TGDrive's local `tg-ws-proxy`-compatible proxy transport.
/// Persists user toggle & port settings, starts/stops the loopback server, and notifies
/// TelegramClient whenever transport configuration changes.
@MainActor
public final class ProxyManager: ObservableObject {
    @Published public private(set) var configuration: TGProxyConfiguration
    @Published public private(set) var runtimeState: ProxyRuntimeState = .disabled
    @Published public private(set) var lastErrorMessage: String?

    private let server: LocalTGWSProxyServer
    private let stateObservationBox = CancellableTaskBox()
    private let defaultsKey = "tgdrive.proxy.configuration.v1"

    public var onTransportChanged: (@Sendable (TGProxyConfiguration, LocalTGWSProxyServer.EndpointInfo?) async -> Void)?

    public init(secretHex: String? = nil) {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(TGProxyConfiguration.self, from: data) {
            self.configuration = decoded
        } else {
            self.configuration = TGProxyConfiguration()
        }
        self.server = LocalTGWSProxyServer(secretHex: secretHex)

        self.stateObservationBox.replace(with: Task { [weak self] in
            guard let self else { return }
            for await state in self.server.stateStream {
                self.runtimeState = state
                if case .failed(let reason) = state {
                    self.lastErrorMessage = reason
                } else if case .running = state {
                    self.lastErrorMessage = nil
                }
            }
        })
    }

    deinit {
        stateObservationBox.cancel()
    }

    public var isEnabled: Bool {
        configuration.isEnabled
    }

    public func currentEndpoint() async -> LocalTGWSProxyServer.EndpointInfo? {
        await server.currentEndpoint()
    }

    /// Starts the proxy immediately if enabled in saved preferences.
    public func bootstrapIfNeeded() async {
        guard configuration.isEnabled else {
            runtimeState = .disabled
            return
        }
        await setEnabled(true)
    }

    /// Toggles local proxy ON or OFF. When ON, starts the local loopback server first
    /// and configures TelegramClient to route ALL traffic strictly through it.
    public func setEnabled(_ enabled: Bool) async {
        var updated = configuration
        updated.isEnabled = enabled
        save(updated)

        if enabled {
            do {
                let endpoint = try await server.start(configuration: updated)
                lastErrorMessage = nil
                runtimeState = await server.currentRuntimeState()
                if let callback = onTransportChanged {
                    await callback(updated, endpoint)
                }
            } catch {
                let message = error.localizedDescription
                lastErrorMessage = message
                runtimeState = .failed(message)
                // Notify client with nil endpoint while isEnabled == true so client stays FAIL-CLOSED!
                if let callback = onTransportChanged {
                    await callback(updated, nil)
                }
            }
        } else {
            await server.stop()
            lastErrorMessage = nil
            runtimeState = .disabled
            if let callback = onTransportChanged {
                await callback(updated, nil)
            }
        }
    }

    public func updateCustomWorkerDomain(_ domain: String) async {
        var updated = configuration
        updated.customWorkerDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        save(updated)
        if updated.isEnabled {
            await setEnabled(true)
        }
    }

    public func updateLocalPort(_ port: UInt16) async {
        var updated = configuration
        updated.localPort = port
        save(updated)
        if updated.isEnabled {
            await setEnabled(true)
        }
    }

    /// Verifies that if proxy mode is enabled, the loopback server is actively running.
    /// Throws `TGDriveError.proxyRequiredButUnavailable` instead of allowing silent direct fallback.
    public func ensureTransportReady() async throws -> LocalTGWSProxyServer.EndpointInfo? {
        guard configuration.isEnabled else { return nil }
        if let endpoint = await server.currentEndpoint() {
            return endpoint
        }
        // Attempt single clean restart before failing closed
        do {
            return try await server.start(configuration: configuration)
        } catch {
            let reason = error.localizedDescription
            lastErrorMessage = reason
            runtimeState = .failed(reason)
            throw TGDriveError.proxyRequiredButUnavailable(reason)
        }
    }

    private func save(_ config: TGProxyConfiguration) {
        self.configuration = config
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}
