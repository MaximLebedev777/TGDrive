@preconcurrency import BackgroundTasks
import SwiftUI
import TGDriveModels
import UI

private final class BGProcessingTaskBox: @unchecked Sendable {
    let raw: BGProcessingTask
    init(_ raw: BGProcessingTask) { self.raw = raw }
}

@main
struct TGDriveApp: App {
    private nonisolated static let backgroundSyncTaskIdentifier = "com.tgdrive.ios.sync"

    @StateObject private var container = TGDriveAppContainer()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        Self.registerBackgroundTasks()
    }

    var body: some Scene {
        WindowGroup {
            TGDriveRootView(container: container)
                .onAppear {
                    BackgroundTaskBridge.shared.attach(container: container)
                }
                .tgOnChange(of: scenePhase) { phase in
                    if phase == .background {
                        Self.scheduleBackgroundSyncIfNeeded()
                    }
                }
        }
    }

    private nonisolated static func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: backgroundSyncTaskIdentifier,
            using: nil
        ) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Self.handleProcessingTask(BGProcessingTaskBox(processingTask))
        }
    }

    private nonisolated static func handleProcessingTask(_ taskBox: BGProcessingTaskBox) {
        let worker = Task { @MainActor in
            await BackgroundTaskBridge.shared.runBackgroundSync()
        }

        taskBox.raw.expirationHandler = {
            worker.cancel()
        }

        Task {
            await worker.value
            taskBox.raw.setTaskCompleted(success: !worker.isCancelled)
        }
    }

    private nonisolated static func scheduleBackgroundSyncIfNeeded() {
        let request = BGProcessingTaskRequest(identifier: backgroundSyncTaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            TGLog.debug("BackgroundTasks", "Background task submission skipped: \(error.localizedDescription)")
        }
    }
}

/// MainActor bridge holding a weak reference to the live app container for BGProcessingTask callbacks.
@MainActor
private final class BackgroundTaskBridge {
    static let shared = BackgroundTaskBridge()
    private weak var container: TGDriveAppContainer?

    func attach(container: TGDriveAppContainer) {
        self.container = container
    }

    func runBackgroundSync() async {
        await container?.handleBackgroundSyncTask()
    }
}
