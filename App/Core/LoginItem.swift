import Foundation
import REngine
import RHome
import ServiceManagement

/// Start at login, as a launch agent that runs this same executable, so there is one app identity for permissions.
/// Registering is never taken as proof: the job is read back from launchd.
enum LoginItem {
    static let label = "com.katipally.rick.engine"
    private static var service: SMAppService { .agent(plistName: label + ".plist") }

    /// Which copy of the app last registered, kept per install so a login turned off stays off and a moved copy is registered again.
    private static let registeredPathKey = "loginItemBundlePath"

    /// Only follows the app when its bundle moves. Nothing registers until the person turns it on in setup or Settings.
    /// An enabled item with no recorded path predates this key and is adopted, since unregistering it could stop the job that is running this process.
    static func ensureRegistered() async {
        guard !TestRun.isolated else { return }
        let seen = UserDefaults.standard.string(forKey: registeredPathKey), here = Bundle.main.bundleURL.path
        switch service.status {
        case .enabled where seen == nil: UserDefaults.standard.set(here, forKey: registeredPathKey); return
        case .enabled where seen != here: try? await unregister()
        default: return
        }
        do { try register() } catch { RickLog.error("Could not register the login item: \(error.localizedDescription)") }
    }

    enum Status: Equatable { case on, off, needsApproval, missing }

    static var status: Status {
        switch service.status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        case .notFound: .missing
        case .notRegistered: .off
        @unknown default: .off
        }
    }

    /// The person's answer from setup or Settings.
    static func set(_ on: Bool) async throws {
        if on { try register() } else if service.status != .notRegistered { try await unregister() }
    }

    private static func unregister() async throws {
        guard !TestRun.isolated else { return }
        try await service.unregister()
    }

    private static func register() throws {
        guard !TestRun.isolated else { return }
        try service.register()
        UserDefaults.standard.set(Bundle.main.bundleURL.path, forKey: registeredPathKey)
    }

    @concurrent static func perform(_ action: LoginAction) async -> String {
        switch action {
        case .status: return await describe()
        case .disable:
            do { try await unregister() } catch { return failed("turn off", error) }
            return "Start at login is off."
        case .enable:
            do { try register() } catch { return failed("turn on", error) }
            guard service.status == .enabled else { return await describe() }
            for _ in 0..<25 {
                if job().isHealthy { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            return await describe()
        }
    }

    private static func failed(_ verb: String, _ error: Error) -> String {
        RickLog.error("Could not \(verb) the login item: \(error.localizedDescription)")
        return "Could not \(verb) start at login. Check System Settings > General > Login Items, then try again."
    }

    @concurrent private static func describe() async -> String {
        switch service.status {
        case .enabled: return job().isHealthy ? "Start at login is on: \(job().summary)." : "Registered, but \(job().summary)."
        case .requiresApproval: return "Waiting for your approval in System Settings > General > Login Items."
        case .notRegistered: return "Start at login is off."
        case .notFound: return "This build has no login item (\(label).plist is missing from the app)."
        @unknown default: return "Start at login is in an unknown state."
        }
    }

    static func job(_ label: String = label) -> LaunchdJob {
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
