import ApplicationServices
import Foundation
import RChat

/// Tells whether a right click, a double or triple click, or a window chord posted to an app's process did anything a read can see. An app that ignores such a gesture says nothing,
/// so each check reads one thing only the gesture's effect explains, again every `poll` until `settle` is up. What cannot be read is `unknown`, never a no-op claim.
enum GestureProbe {
    enum Verdict: Sendable, Equatable { case seen, nothing, unknown }

    static let settle = Duration.milliseconds(400), poll = Duration.milliseconds(50)
    private static let menuRoles: Set<String> = ["AXMenu", "AXMenuItem"]
    /// Chords whose result is a window opening, closing or minimizing, which a window list shows.
    private static let windowChords: Set<Set<String>> = [["cmd", "w"], ["cmd", "shift", "w"], ["cmd", "m"]]

    struct MenuState: Sendable, Equatable {
        var popups: Set<Int>
        var focusedMenu: Bool
    }

    struct WindowState: Sendable, Equatable {
        var ids: Set<Int>
        var title: String?
        var minimized: Bool
    }

    static func isWindowChord(_ names: [String]) -> Bool {
        windowChords.contains(Set(names.map { $0.lowercased() == "command" ? "cmd" : $0.lowercased() }))
    }

    /// The windows of `pid` on screen below the pop-up menu level, where sheets and panels are listed beside the app's own windows.
    static func windows(of pid: pid_t, in records: [WindowRecord]) -> Set<Int> {
        Set(records.filter { $0.pid == pid && $0.isOnScreen && $0.layer < KeyFocusGuard.popupMenuLayer }.map(\.windowID))
    }

    /// Nil when the window list is empty, so the machine could not be read. O(windows) plus two accessibility reads.
    static func menuState(of pid: pid_t, records: [WindowRecord], app: any ComputerElement) -> MenuState? {
        guard !records.isEmpty else { return nil }
        let popups = Set(records.filter { $0.pid == pid && $0.isOnScreen && $0.layer >= KeyFocusGuard.popupMenuLayer }.map(\.windowID))
        return MenuState(popups: popups, focusedMenu: menuRoles.contains(app.element(kAXFocusedUIElementAttribute)?.node().role ?? ""))
    }

    static func windowState(of pid: pid_t, records: [WindowRecord], app: any ComputerElement) -> WindowState? {
        guard !records.isEmpty else { return nil }
        let focused = app.element(kAXFocusedWindowAttribute)
        return WindowState(ids: windows(of: pid, in: records), title: focused?.text(kAXTitleAttribute), minimized: focused?.text(kAXMinimizedAttribute) == "1")
    }

    static func menu(before: MenuState, now: MenuState?) -> Verdict {
        guard let now else { return .unknown }
        return !now.popups.subtracting(before.popups).isEmpty || (now.focusedMenu && !before.focusedMenu) ? .seen : .nothing
    }

    static func windows(before: WindowState, now: WindowState?) -> Verdict {
        guard let now else { return .unknown }
        return now == before ? .nothing : .seen
    }

    /// A double or triple click selects a word or a line, so a selection that is empty or did not move means it was not taken. A selection that was already there and stayed proves nothing.
    static func selection(before: NSRange, after: NSRange?) -> Verdict {
        guard let after else { return .unknown }
        if after.length > 0, after != before { return .seen }
        return before.length > 0 && after == before ? .unknown : .nothing
    }
}

extension RickComputerDriver {
    /// Sends the gesture with `send`, then reads again for up to `GestureProbe.settle` until `judge` sees its effect. A reply that proved nothing itself becomes `confirmed` when the effect is
    /// seen and `suspected_noop` when it is not; nothing changes when the baseline cannot be read or the verdict is unknown.
    func observing<State: Sendable>(baseline: @escaping @Sendable () -> State?, judge: @escaping @Sendable (State) -> GestureProbe.Verdict, proof: String, silent: String,
                                    send: () async throws -> JSONValue) async throws -> JSONValue {
        let before = try await bounded(Self.actionSeconds, baseline) ?? nil
        let reply = try await send()
        guard let before else { return reply }
        let end = ContinuousClock.now + GestureProbe.settle
        var verdict = GestureProbe.Verdict.unknown
        while true {
            verdict = try await bounded(Self.actionSeconds, { judge(before) }) ?? .unknown
            guard verdict == .nothing, ContinuousClock.now < end else { break }
            try await Task.sleep(for: GestureProbe.poll)
        }
        return Self.judged(reply, verdict, proof: proof, silent: silent)
    }

    private static func judged(_ reply: JSONValue, _ verdict: GestureProbe.Verdict, proof: String, silent: String) -> JSONValue {
        guard verdict != .unknown, case .object(var fields) = reply, case .object(var data)? = fields["structuredContent"], data["effect"] == .string("unverifiable"),
              reply["isError"] != .bool(true) else { return reply }
        if verdict == .seen {
            data["effect"] = .string("confirmed")
            data["evidence"] = .array([.object(["kind": .string(proof)])])
        } else {
            data["effect"] = .string("suspected_noop")
            data["gesture_probe"] = .string(silent)
        }
        fields["structuredContent"] = .object(data)
        return .object(fields)
    }

    /// A shortcut that opens, closes or minimizes a window is checked against the app's windows; any other chord is sent as it is.
    func sendingChord(_ names: [String], _ args: ComputerArguments, _ call: ComputerInputRequest, send: () async throws -> JSONValue) async throws -> JSONValue {
        guard let pid = call.target?.pid, GestureProbe.isWindowChord(names) else { return try await send() }
        let host = self.host, app = ax.application(pid: pid)
        return try await observing(baseline: { GestureProbe.windowState(of: pid, records: host.windows(), app: app) },
                                   judge: { GestureProbe.windows(before: $0, now: GestureProbe.windowState(of: pid, records: host.windows(), app: app)) },
                                   proof: "window_changed", silent: "window_unchanged", send: send)
    }
}
