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

/// Read-only: asks the in-process driver for its health and Rick's own grants, without capturing the screen,
/// opening a browser, or sending input to any app.
public enum ComputerDriverDiagnostics {
    public static func check() async -> String {
        RickLog.debug("Starting read-only computer driver diagnostics.")
        let driver = RickComputerDriver.native()
        defer { Task { await driver.close() } }
        do {
            let health = try await driver.call("health_report", [:])
            let permissions = try await driver.call("check_permissions", [:])
            return report(health: health, permissions: permissions, identity: .current)
        } catch {
            return "Computer driver check failed: \(error.localizedDescription)"
        }
    }

    static func report(health: JSONValue, permissions: JSONValue, identity: ComputerAppIdentity) -> String {
        func allowed(_ key: String) -> Bool { permissions["structuredContent"]?[key] == .bool(true) }
        let ax = allowed("accessibility"), capture = allowed("screen_recording")
        guard health["structuredContent"]?["status"] == .string("pass") else {
            return "Computer driver check failed: the in-process driver did not report healthy."
        }
        var message = "Computer driver runs inside Rick. Accessibility: \(ax ? "allowed" : "not allowed"). Screen Recording: \(capture ? "allowed" : "not allowed").\nRunning copy: \(identity.path)\n\(identity.signingSummary)"
        if !ax || !capture {
            message += "\nGrant the missing access to this exact running copy of Rick; restart it after a Screen Recording change if macOS requests it."
        }
        return message
    }
}
