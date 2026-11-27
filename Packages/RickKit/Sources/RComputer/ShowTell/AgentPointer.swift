import CoreGraphics
import Foundation
import RChat
import RHome

/// Glides Rick's agent cursor, the overlay the driver draws, to a screen point while Rick explains. It moves only the overlay: the real pointer stays where the person left it, and no
/// app is told anything. Because it changes nothing, it skips the approval a real action needs.
@MainActor
public final class AgentPointer {
    public static let shared = AgentPointer()

    /// The driver keeps one cursor per session label, so Rick's pointing never moves, or is moved by, the cursor of a task.
    static let session = "rick-pointer"
    private let host: DriverHost
    private var latest: CGPoint?
    private var flying = false
    /// The cursor has moved since its session began, so the driver holds a session to end.
    private var moved = false
    /// The driver never revives an ended session name, so each time the session ends the next one takes a new label.
    private var episode = 0
    private var label: String { episode == 0 ? Self.session : "\(Self.session)-\(episode)" }

    init(host: DriverHost = .shared) { self.host = host }

    /// Moves toward `point`, in global Quartz points. A point that arrives while the cursor is still gliding replaces any waiting one, so the cursor never falls behind the speech.
    /// Dropped when the driver is busy with a task's call, and when the point is not finite. Never throws.
    public func glide(to point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return }
        latest = point
        guard !flying else { return }
        flying = true
        Task { await fly() }
    }

    /// Ends the pointer's driver session so its cursor overlay hides and nothing lingers, and drops a glide that still waits. Does nothing when the cursor never moved.
    public func end() {
        latest = nil
        guard moved else { return }
        moved = false
        let ended = label
        episode += 1
        Task {
            do { _ = try await host.call(name: "end_session", arguments: .object(["session": .string(ended)])) }
            catch { RickLog.error("The agent cursor session could not end: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        }
    }

    private func fly() async {
        defer { flying = false }
        while let point = latest {
            latest = nil
            guard !(await host.isBusy) else { return }
            moved = true
            do {
                let result = try await host.call(name: "move_cursor", arguments: .object(["x": .number(point.x), "y": .number(point.y), "session": .string(label)]))
                if result["isError"] == .bool(true) { RickLog.error("The agent cursor could not move: \(result["content"]?.array?.first?["text"]?.string ?? "no reason given")") }
            } catch {
                RickLog.error("The agent cursor could not move: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
            }
        }
    }
}
