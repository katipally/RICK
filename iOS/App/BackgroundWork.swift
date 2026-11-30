import BackgroundTasks
import Foundation
import os
import RHome
import RPhone
import RSync

/// What runs when the system gives the app a few background seconds, for the times a CloudKit push was throttled or never came: a refresh pulls the sync and brings a Live Activity up to date, and a longer
/// processing window runs the short routines no Mac has taken. The system decides when, so nothing here is on a timer; both are asked for when the app goes to the background and withdrawn when it comes back.
enum BackgroundWork {
    static let refresh = "com.katipally.rick.ios.refresh"
    static let processing = "com.katipally.rick.ios.processing"
    /// How soon the system may first run a refresh, and a processing window.
    private static let refreshAfter: TimeInterval = 15 * 60, processingAfter: TimeInterval = 30 * 60
    /// What a refresh spends on routines: the system's window is about 30 seconds, and the sync comes first.
    private static let refreshRoutineBudget = Duration.seconds(12)
    /// What a processing window spends on routines, which the system allows minutes for.
    private static let processingBudget = Duration.seconds(150)

    /// Must run before the app finishes launching.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refresh, using: nil) { run($0, routines: refreshRoutineBudget) }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: processing, using: nil) { run($0, routines: processingBudget) }
    }

    static func schedule() {
        let scheduler = BGTaskScheduler.shared
        let again = BGAppRefreshTaskRequest(identifier: refresh)
        again.earliestBeginDate = .now.addingTimeInterval(refreshAfter)
        let routines = BGProcessingTaskRequest(identifier: processing)
        routines.earliestBeginDate = .now.addingTimeInterval(processingAfter)
        routines.requiresNetworkConnectivity = true
        for request in [again, routines] {
            scheduler.submitTaskRequest(request) { error in
                if let error { RickLog.error("Could not schedule background work: \(error.localizedDescription)") }
            }
        }
    }

    static func cancel() { BGTaskScheduler.shared.cancelAllTaskRequests() }

    private static func run(_ task: BGTask, routines budget: Duration) {
        schedule()
        let expired = Expiry()
        nonisolated(unsafe) let finishing = task
        let work = Task {
            let finished = await perform(budget: budget, expired: expired)
            finishing.setTaskCompleted(success: finished)
        }
        task.expirationHandler = {
            expired.set()
            work.cancel()
        }
    }

    private static func perform(budget: Duration, expired: Expiry) async -> Bool {
        guard let graph = try? await AppEnvironment.shared.resolve() else { return false }
        await graph.sync.start()
        await graph.sync.fetchNow(.push)
        await TaskActivityCenter.refresh(graph.services.work)
        guard !expired.isSet, let runner = graph.routineRunner else { return true }
        await runner.runDue(budget: budget, expired: { expired.isSet })
        return !expired.isSet
    }

    private final class Expiry: Sendable {
        private let flag = OSAllocatedUnfairLock(initialState: false)
        var isSet: Bool { flag.withLock { $0 } }
        func set() { flag.withLock { $0 = true } }
    }
}
