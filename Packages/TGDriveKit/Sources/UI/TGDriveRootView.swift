import Authentication
import CloudManager
import Settings
import SwiftUI
import TGDriveModels

/// Root router switching cleanly between Onboarding/Auth, Cloud Setup/Selection, and Main Tabs.
public struct TGDriveRootView: View {
    @ObservedObject private var container: TGDriveAppContainer
    @ObservedObject private var authManager: AuthenticationManager
    @ObservedObject private var cloudManager: CloudManager
    @ObservedObject private var settingsStore: SettingsStore

    public init(container: TGDriveAppContainer) {
        self.container = container
        self._authManager = ObservedObject(wrappedValue: container.authManager)
        self._cloudManager = ObservedObject(wrappedValue: container.cloudManager)
        self._settingsStore = ObservedObject(wrappedValue: container.settingsStore)
    }

    public var body: some View {
        Group {
            if authManager.authStep != .ready {
                OnboardingAuthFlowView(
                    authManager: container.authManager,
                    proxyManager: container.proxyManager
                )
            } else {
                switch cloudManager.setupState {
                case .ready:
                    MainTabShellView(container: container)
                case .idle, .discovering, .creatingChannel, .awaitingUserSelection, .failed:
                    CloudSetupFlowView(
                        cloudManager: container.cloudManager,
                        proxyManager: container.proxyManager,
                        onSignOut: {
                            Task { await container.handleSignOut(clearAPICredentials: false) }
                        }
                    )
                }
            }
        }
        .preferredColorScheme(resolvedColorScheme)
        .task {
            await container.bootstrap()
        }
    }

    private var resolvedColorScheme: ColorScheme? {
        switch settingsStore.themeMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

private struct MainTabShellView: View {
    @ObservedObject var container: TGDriveAppContainer
    @State private var selectedTab: Int = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeDashboardView(container: container, onOpenMyCloud: { selectedTab = 1 })
                .tabItem {
                    Label(TGL10n.tr("tab.home"), systemImage: "icloud.fill")
                }
                .tag(0)

            MyCloudView(
                recoveryManager: container.recoveryManager,
                cloudManager: container.cloudManager,
                settingsStore: container.settingsStore
            )
            .tabItem {
                Label(TGL10n.tr("tab.my_cloud"), systemImage: "photo.on.rectangle.angled")
            }
            .tag(1)

            SettingsView(container: container)
                .tabItem {
                    Label(TGL10n.tr("tab.settings"), systemImage: "gearshape.fill")
                }
                .tag(2)
        }
    }
}
