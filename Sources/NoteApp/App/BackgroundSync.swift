#if canImport(UIKit)
import BackgroundTasks
import Foundation

/// Sync while the app is not on screen. iPadOS decides when (roughly: more often
/// for an app that is used often, on Wi-Fi and power), so this complements the
/// sync that runs when the app opens rather than replacing it.
///
///  - refresh: a short wake-up; follows the change feed only (a handful of requests).
///  - processing: a longer one with network; may also list the whole NAS folder.
enum BackgroundSync {
    static let refreshID = "com.lemon7679.note.sync.refresh"
    static let processingID = "com.lemon7679.note.sync.processing"

    /// Identifiers the bundle allows (Info.plist). Registering any other one would crash.
    private static let permitted: Set<String> = Set(
        Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? [])

    /// Call once, before the app has finished launching.
    static func register(_ app: AppModel) {
        for (id, catchUp) in [(refreshID, false), (processingID, true)] where permitted.contains(id) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
                handle(task, app: app, catchUp: catchUp)
            }
        }
    }

    /// Asks for the next wake-ups (when the app goes to the background, and after each run).
    static func schedule() {
        if permitted.contains(refreshID) {
            let request = BGAppRefreshTaskRequest(identifier: refreshID)
            request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
            try? BGTaskScheduler.shared.submit(request)
        }
        if permitted.contains(processingID) {
            let request = BGProcessingTaskRequest(identifier: processingID)
            request.requiresNetworkConnectivity = true
            request.requiresExternalPower = false
            request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
            try? BGTaskScheduler.shared.submit(request)
        }
    }

    private static func handle(_ task: BGTask, app: AppModel, catchUp: Bool) {
        schedule()
        task.expirationHandler = {
            Task { @MainActor in app.cancelRunningSyncs() }
        }
        Task { @MainActor in
            let ok = await app.syncAllAndWait(catchUp: catchUp)
            task.setTaskCompleted(success: ok)
        }
    }
}
#endif
