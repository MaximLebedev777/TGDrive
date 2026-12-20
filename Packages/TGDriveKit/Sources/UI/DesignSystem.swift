import Foundation
import ProxyManager
import SwiftUI
import TGDriveModels

// MARK: - iOS 16 / 17+ Safe Modifiers

public extension View {
    @ViewBuilder
    func tgOnChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(iOS 17.0, *) {
            self.onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            self.onChange(of: value, perform: action)
        }
    }

    func tgCardStyle() -> some View {
        self
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
            )
    }
}

// MARK: - TGDrive Brand Identity

public struct TGDriveLogoView: View {
    public let size: CGFloat

    public init(size: CGFloat = 56) {
        self.size = size
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.12, green: 0.56, blue: 0.96),
                            Color(red: 0.05, green: 0.36, blue: 0.84)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .shadow(color: Color.blue.opacity(0.28), radius: size * 0.16, x: 0, y: size * 0.08)

            Image(systemName: "icloud.and.arrow.up.fill")
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(.white)
                .offset(y: -size * 0.02)
        }
        .frame(width: size, height: size)
        .accessibilityLabel("TGDrive")
    }
}

// MARK: - Persistent Local Proxy Toggle Bar (Visible on Auth, Home, Settings)

public struct PersistentProxyToggleBar: View {
    @ObservedObject private var proxyManager: ProxyManager
    @State private var isToggling = false

    public init(proxyManager: ProxyManager) {
        self.proxyManager = proxyManager
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(indicatorColor.opacity(0.16))
                        .frame(width: 34, height: 34)
                    Image(systemName: proxyManager.isEnabled ? "shield.lefthalf.filled" : "network")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(indicatorColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Включить прокси")
                        .font(.subheadline.weight(.semibold))
                    Text(proxyManager.runtimeState.statusDescription)
                        .font(.caption)
                        .foregroundStyle(isErrorState ? Color.red : Color.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                if isToggling {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Toggle("", isOn: Binding(
                        get: { proxyManager.isEnabled },
                        set: { newValue in
                            Task {
                                isToggling = true
                                await proxyManager.setEnabled(newValue)
                                isToggling = false
                            }
                        }
                    ))
                    .labelsHidden()
                    .tint(.blue)
                }
            }

            if let error = proxyManager.lastErrorMessage, proxyManager.isEnabled {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text("Прямое соединение заблокировано при активном прокси: \(error)")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isErrorState ? Color.red.opacity(0.4) : Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var isErrorState: Bool {
        if case .failed = proxyManager.runtimeState { return true }
        return false
    }

    private var indicatorColor: Color {
        switch proxyManager.runtimeState {
        case .disabled: return .secondary
        case .starting: return .orange
        case .running: return .green
        case .failed: return .red
        }
    }
}

// MARK: - iOS 16 Compatible Empty State

public struct TGEmptyStateView: View {
    public let systemImage: String
    public let title: String
    public let subtitle: String
    public let actionTitle: String?
    public let action: (() -> Void)?

    public init(
        systemImage: String,
        title: String,
        subtitle: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.systemImage = systemImage
        self.title = title
        self.subtitle = subtitle
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }
}

// MARK: - Connection Status Pill

public struct ConnectionStatusBadge: View {
    public let status: TelegramConnectionStatus

    public init(status: TelegramConnectionStatus) {
        self.status = status
    }

    public var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            Text(status.localizedTitle)
                .font(.caption.weight(.medium))
                .foregroundStyle(dotColor == .red ? .red : .secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(dotColor.opacity(0.12)))
    }

    private var dotColor: Color {
        switch status {
        case .ready: return .green
        case .connecting, .connectingToProxy, .updating: return .orange
        case .waitingForNetwork, .disconnected: return .gray
        case .proxyError: return .red
        }
    }
}
