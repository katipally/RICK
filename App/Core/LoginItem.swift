import Foundation
import REngine
import ServiceManagement

/// Start at login, as a launch agent that runs this same executable with `--engine`, so there is one app identity for permissions.
/// Registering is never taken as proof: the job is read back from launchd.
enum LoginItem {
    static let label = "com.rick.app.engine"
    private static var service: SMAppService { .agent(plistName: label + ".plist") }

    /// Registered and the job is alive or ran cleanly, as launchd reports it.
    static var isRunning: Bool { service.status == .enabled && job().isHealthy }

    static func perform(_ action: LoginAction) async -> String {
        switch action {
        case .status: return await describe()
        case .disable:
            do { try await service.unregister() } catch { return "Could not turn off start at login: \(error.localizedDescription)" }
            return "Start at login is off."
        case .enable:
            do { try service.register() } catch { return "Could not register the login item: \(error.localizedDescription)" }
            guard service.status == .enabled else { return await describe() }
            for _ in 0..<25 {
                if job().isHealthy { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            return await describe()
        }
    }

    private static func describe() async -> String {
        switch service.status {
        case .enabled: return job().isHealthy ? "Start at login is on: \(job().summary)." : "Registered, but \(job().summary)."
        case .requiresApproval: return "Waiting for your approval in System Settings > General > Login Items."
        case .notRegistered: return "Start at login is off."
        case .notFound: return "This build has no login item (\(label).plist is missing from the app)."
        @unknown default: return "Start at login is in an unknown state."
        }
    }

    private static func job() -> LaunchdJob {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "gui/\(getuid())/\(label)"]
        process.standardOutput = pipe
        process.standardError = pipe
        guard (try? process.run()) != nil else { return .notLoaded }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return LaunchdJob.parse(String(decoding: data, as: UTF8.self))
    }
}
