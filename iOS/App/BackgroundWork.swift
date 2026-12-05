import BackgroundTasks
import Foundation
import RHome
import RPhone
import RSync

/// What runs when the system gives the app a few background seconds, for the times a CloudKit push was throttled or never came: a refresh pulls the sync and brings a Live Activity up to date.
/// The system decides when, so nothing here is on a timer; it is asked for when the app goes to the background and withdrawn when it comes back.
enum BackgroundWork {
    static let refresh = "com.katipally.rick.ios.refresh"
    /// How soon the system may first run a refresh.
    private static let refreshAfter: TimeInterval = 15 * 60

    /// Must run before the app finishes launching.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refresh, using: nil) { run($0) }
    }

    static func schedule() {
        let again = BGAppRefreshTaskRequest(identifier: refresh)
        again.earliestBeginDate = .now.addingTimeInterval(refreshAfter)
        BGTaskScheduler.shared.submitTaskRequest(again) { error in
            if let error { RickLog.error("Could not schedule background work: \(error.localizedDescription)") }
        }
    }

    /// Only the refresh: cancelling every request would also withdraw a running reply's continued-processing request.
    static func cancel() { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refresh) }

    private static func run(_ task: BGTask) {
        schedule()
        nonisolated(unsafe) let finishing = task
        let work = Task {
            let finished = await perform()
            finishing.setTaskCompleted(success: finished)
        }
        task.expirationHandler = { work.cancel() }
    }

    private static func perform() async -> Bool {
        guard let graph = try? await AppEnvironment.shared.resolve() else { return false }
        await graph.sync.start()
        await graph.sync.fetchNow(.push)
        await TaskActivityCenter.refresh(graph.services.work)
        return true
    }
}
