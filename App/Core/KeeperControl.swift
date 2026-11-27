import Foundation
import RHome
import Security
import ServiceManagement

/// Rick Keeper, the launch agent that keeps your iPhone answering while Rick is not running. It is registered only while the iPhone link is on.
/// Registering is never taken as proof: the job is read back from launchd.
enum KeeperControl {
    static let label = "com.katipally.rick.keeper"
    private static var service: SMAppService { .agent(plistName: label + ".plist") }

    /// Which copy of the app last registered the keeper, so a moved copy registers it again.
    private static let registeredPathKey = "keeperBundlePath"

    /// The keeper's code directory hash when it was registered, so a re-signed keeper registers again.
    private static let registeredSignatureKey = "keeperSignature"

    private static var signature: String? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rick-keeper") as CFURL
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let unique = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    static var isRegistered: Bool { service.status == .enabled || service.status == .requiresApproval }

    /// Waiting for the person to approve the keeper in System Settings > General > Login Items.
    static var needsApproval: Bool { service.status == .requiresApproval }

    /// Registers the keeper, and again when this copy of the app or the keeper's signature is not the one it was registered with.
    @concurrent static func ensureRegistered() async {
        let here = Bundle.main.bundleURL.path
        let signed = signature
        let defaults = UserDefaults.standard
        switch service.status {
        case .enabled where defaults.string(forKey: registeredPathKey) == here && defaults.string(forKey: registeredSignatureKey) == signed, .requiresApproval: return
        case .enabled: try? await service.unregister()
        default: break
        }
        do { try service.register() } catch { return RickLog.error("Could not register the keeper: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        defaults.set(here, forKey: registeredPathKey)
        defaults.set(signed, forKey: registeredSignatureKey)
        for _ in 0..<25 {
            if LoginItem.job(label).isHealthy { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
        RickLog.error("The keeper is registered but \(LoginItem.job(label).summary, privacy: .public).")
    }

    @concurrent static func unregister() async {
        do { try await service.unregister() } catch { RickLog.error("Could not unregister the keeper: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        UserDefaults.standard.removeObject(forKey: registeredPathKey)
        UserDefaults.standard.removeObject(forKey: registeredSignatureKey)
    }

    /// Has the keeper delete what it stores and let the lid go. Nil when it did, or when this build has no keeper; else why it could not.
    @concurrent static func erase(timeout: Duration = .seconds(5)) async -> String? {
        let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rick-keeper")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { return nil }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--erase"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return error.localizedDescription }
        let deadline = ContinuousClock.now + timeout
        while process.isRunning, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        guard !process.isRunning else { process.terminate(); return String(localized: "it did not finish in time") }
        return process.terminationStatus == 0 ? nil : String(localized: "it exited with status \(process.terminationStatus)")
    }
}
