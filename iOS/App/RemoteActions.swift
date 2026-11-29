import Foundation
import GRDB
import RHome
import LocalAuthentication
import RCore
import RPhone
import RSync
import UIKit

/// What a notification button, a Live Activity button or an intent does without the app on screen. Each runs in a process the system started for the tap, builds the app's services as the push handler does,
/// and returns as soon as the work is handed on: an answer comes back as a notification and a Live Activity update.
enum RemoteActions {
    /// Allows or denies a Mac request. Deny is always open; Approve follows `RemoteApprovalPolicy`, so a request that needs a face is allowed only with `verified`.
    /// True when the answer was written. False leaves the request for the person to open: it is gone, or this button may not answer it.
    @discardableResult
    static func decide(_ approval: String, allow: Bool, verified: Bool = false) async -> Bool {
        guard let graph = try? await AppEnvironment.shared.resolve() else { return false }
        let work = graph.services.work
        var found: ApprovalView?
        for await snapshot in work.snapshots() {
            found = snapshot.approvals.first { $0.id == approval && $0.state == .pending }
            break
        }
        guard let found else { return false }
        let way = RemoteApprovalPolicy.way(for: found)
        guard !allow || way == .direct || (way == .faceID && verified) else { return false }
        do { try await work.decide(approval, allow ? .allowOnce : .deny, holdMs: allow ? RemoteApprovalPolicy.holdMs(way) : 0) } catch {
            RickLog.error("Could not answer a request from a button: \(error.localizedDescription)")
            return false
        }
        await graph.sync.start()
        // The Mac waits on this record, so it goes out now, but a slow network must not hold the tap's process: the sync engine sends it later if this gives up.
        let sync = graph.sync
        let (done, finish) = AsyncStream<Void>.makeStream()
        Task { _ = await sync.flush([SyncKey(.approvalDecision, SyncName.decision(approval))]); finish.yield() }
        Task { try? await Task.sleep(for: flushLimit); finish.finish() }
        for await _ in done { break }
        await TaskActivityCenter.refresh(work)
        return true
    }

    private static let flushLimit = Duration.seconds(5)

    /// Sends `text` as the person's message in `thread`, which starts a phone turn. A turn already running keeps its place: the words come back as a notice, not lost.
    /// True when the turn started.
    @discardableResult
    static func reply(_ text: String, in thread: String) async -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, let graph = try? await AppEnvironment.shared.resolve() else { return false }
        let turns = graph.services.turns
        do {
            try await turns.send(text: words, attachments: [], in: thread)
            await keepRunning(turns)
            return true
        } catch {
            RickLog.error("Could not send a reply from a button: \(error.localizedDescription)")
            await ReplyNotifier.shared.note(title: String(localized: "Your reply was not sent"), body: words, thread: thread)
            return false
        }
    }

    /// The chat a Mac task belongs to, for a reply to its alert. A task a phone started has the chat in its row; the Mac's own id is the engine's.
    static func thread(ofTask task: String) async -> String? {
        guard let graph = try? await AppEnvironment.shared.resolve() else { return nil }
        return try? await graph.database.reader.read { db in
            try String.fetchOne(db, sql: "SELECT conversation FROM mac_task WHERE (id = ? OR engine_task = ?) AND conversation IS NOT NULL LIMIT 1", arguments: [task, task])
        }
    }

    /// Asks for the device's Face ID, or its passcode when Face ID is not available. It waits for the app to come to the front, which a button that opens the app does a moment after the tap.
    @MainActor static func verifyOwner(reason: String) async -> Bool {
        for _ in 0..<20 where UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(250)) }
        return (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }

    /// A turn started while the app is not in front gets the system's background grace, so it can finish.
    @MainActor private static func keepRunning(_ turns: PhoneTurnService) {
        if UIApplication.shared.applicationState != .active { turns.sceneDidBackground() }
    }
}
