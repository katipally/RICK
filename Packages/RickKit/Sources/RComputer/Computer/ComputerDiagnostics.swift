import Foundation
import RChat
import RHome
import os

/// Timed phases of one computer action (gate, lock, driver call, read, capture, perception, settle, ...). Each is a signpost interval in category `computer.phase`
/// and, when it ends, one debug line `phase <name> <ms> ms [detail]`, so a live run shows where an action's time goes. Names are static; `detail` runs only when the line is written.
enum ComputerPhase {
    private static let signposter = OSSignposter(subsystem: RickLog.subsystem, category: "computer.phase")

    static func measure<T>(_ name: StaticString, _ detail: @autoclosure () -> String = "", isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T) async rethrows -> T {
        let id = signposter.makeSignpostID(), state = signposter.beginInterval(name, id: id), start = ContinuousClock.now
        defer { end(name, state, since: start, detail) }
        return try await body()
    }

    static func timed<T>(_ name: StaticString, _ detail: @autoclosure () -> String = "", _ body: () throws -> T) rethrows -> T {
        let id = signposter.makeSignpostID(), state = signposter.beginInterval(name, id: id), start = ContinuousClock.now
        defer { end(name, state, since: start, detail) }
        return try body()
    }

    private static func end(_ name: StaticString, _ state: OSSignpostIntervalState, since start: ContinuousClock.Instant, _ detail: () -> String) {
        signposter.endInterval(name, state)
        let parts = (ContinuousClock.now - start).components
        let extra = detail()
        RickLog.debug("phase \(name) \(String(format: "%.1f", Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)) ms" + (extra.isEmpty ? "" : " " + extra))
    }
}

/// Read-only: asks the embedded driver for its health and the grants it sees, without capturing the screen,
/// opening a browser, or sending input to any app.
public enum ComputerDriverDiagnostics {
    public static func check(host: CuaDriverHost = .shared) async -> String {
        RickLog.debug("Starting read-only computer driver diagnostics.")
        do {
            let health = try await host.call(name: "health_report", arguments: .object([:]))
            let permissions = try await host.call(name: "check_permissions", arguments: .object(["prompt": .bool(false)]))
            return report(health: health, permissions: permissions, identity: .current)
        } catch {
            return "Computer driver check failed: \(error.localizedDescription)"
        }
    }

    static func report(health: JSONValue, permissions: JSONValue, identity: ComputerAppIdentity) -> String {
        func allowed(_ key: String) -> Bool { permissions["structuredContent"]?[key] == .bool(true) }
        let ax = allowed("accessibility"), capture = allowed("screen_recording")
        guard health["structuredContent"]?["status"] == .string("pass") else {
            return "Computer driver check failed: the embedded driver did not report healthy."
        }
        guard (permissions["structuredContent"]?["source"]?["attribution"]?.string ?? "host") == "host" else {
            return "Computer driver check failed: the driver is judged by another app's grants, not Rick's, so the grants it reports are not Rick's. Quit Rick and open it from Finder or the Dock, not from a terminal or an IDE."
        }
        var message = "Computer driver runs inside Rick. Accessibility: \(ax ? "allowed" : "not allowed"). Screen Recording: \(capture ? "allowed" : "not allowed").\nRunning copy: \(identity.path)\n\(identity.signingSummary)"
        if !ax || !capture {
            message += "\nGrant the missing access to this exact running copy of Rick; restart it after a Screen Recording change if macOS requests it."
        }
        return message
    }
}
