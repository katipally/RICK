import Foundation
import RChat
import RCore
import RHome
import RStore

/// Runs short routines on the phone with the phone's own tools, in the few seconds or minutes the system grants a background task. It takes only the slots `RoutineClaims` offers (a routine that may run on any
/// device, left unclaimed while no Mac is heard from) and wins each against iCloud before it starts. A run that cannot finish inside its budget is stopped and recorded with the reason, so a routine never shows
/// as running forever. The turn is the one a typed message starts, so its reply lands in the routine's chat. The routine's notify policy decides whether the result is announced: the phone has no end-of-run verdict
/// to offer, so `worthIt` stays quiet.
@MainActor
public final class PhoneRoutineRunner {
    private let claims: RoutineClaims
    private let turns: PhoneTurnService
    private let sessions: SessionManager
    /// Told when a run ended with a reply, for the routines that notify.
    private let onRan: @Sendable (_ routine: Routine, _ thread: String, _ summary: String) async -> Void
    /// Most slots one background window takes; the rest wait for the next.
    private static let perWindow = 3

    public init(claims: RoutineClaims, turns: PhoneTurnService, sessions: SessionManager, onRan: @escaping @Sendable (_ routine: Routine, _ thread: String, _ summary: String) async -> Void) {
        self.claims = claims; self.turns = turns; self.sessions = sessions; self.onRan = onRan
    }

    /// Runs what is due until `budget` is spent or `expired` says the system wants the time back. Returns how many slots it won.
    @discardableResult
    public func runDue(budget: Duration, expired: @escaping @Sendable () -> Bool) async -> Int {
        let deadline = ContinuousClock.now + budget
        var won = 0
        for slot in await claims.claimable().prefix(Self.perWindow) {
            guard !expired(), ContinuousClock.now < deadline else { break }
            guard case .won(let run) = await claims.claim(slot) else { continue }
            await perform(slot, run: run, until: deadline, expired: expired)
            won += 1
        }
        return won
    }

    private func perform(_ slot: RoutineClaims.Slot, run: Int64, until deadline: ContinuousClock.Instant, expired: @escaping @Sendable () -> Bool) async {
        func fail(_ reason: String, _ skip: RunSkip = .launchFailed) async { await claims.finish(slot, run: run, summary: reason, verdict: nil, failed: true, skip: skip) }
        guard !turns.isRunning else { return await fail(String(localized: "The phone was busy with a chat.", bundle: .module, comment: "Why a routine did not run on the iPhone"), .capacity) }
        let routine = slot.routine
        let thread: String
        do { thread = try await sessions.routineThread(id: routine.id, name: routine.name) } catch { return await fail(error.localizedDescription) }
        do { try await turns.send(text: routine.prompt, attachments: [], in: thread) } catch { return await fail(error.localizedDescription) }
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.turns.finishedRunning(); return true }
            group.addTask {
                while ContinuousClock.now < deadline, !expired() { try? await Task.sleep(for: .milliseconds(500)) }
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        guard finished else {
            await turns.stop()
            return await fail(String(localized: "It ran out of background time on the phone.", bundle: .module, comment: "Why a routine stopped on the iPhone"), .interrupted)
        }
        let reply = await sessions.recentMessages(inSegment: thread, limit: 2).last { $0.role == .assistant }
        let summary = reply?.reply.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !summary.isEmpty else { return await fail(String(localized: "It had nothing to say.", bundle: .module, comment: "Why a routine run on the iPhone has no result")) }
        await claims.finish(slot, run: run, summary: summary, verdict: nil, failed: false)
        if routine.options.notify == .always { await onRan(routine, thread, summary) }
    }
}
