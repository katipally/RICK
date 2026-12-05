import AppKit
import Observation
import RHome
import ServiceManagement

/// The admin helper that keeps a closed lid awake. It is a root daemon, so the person approves it once in System Settings > General > Login Items.
@MainActor @Observable
final class LidHelperControl {
    /// `missing` is a build without the helper's plist inside the app, which no button can fix.
    enum State: Equatable { case missing, notInstalled, needsApproval, ready, failed(String) }

    private(set) var state = State.notInstalled
    @ObservationIgnored private var failure: String?
    @ObservationIgnored private var observer: (any NSObjectProtocol)?

    nonisolated static var service: SMAppService { .daemon(plistName: "com.katipally.rick.lidhelper.plist") }

    init() {
        refresh()
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.refresh() } }
    }

    isolated deinit { observer.map(NotificationCenter.default.removeObserver) }

    /// Reads where the approval stands, which changes outside Rick.
    func refresh() {
        switch Self.service.status {
        case .enabled: state = .ready
        case .requiresApproval: state = .needsApproval
        case .notRegistered: state = failure.map(State.failed) ?? .notInstalled
        case .notFound: state = .missing
        @unknown default: state = .failed(String(localized: "The admin helper is in an unknown state."))
        }
    }

    func install() {
        guard !TestRun.isolated else { return }
        failure = nil
        do { try Self.service.register() } catch {
            let code = (error as NSError).domain == SMAppServiceErrorDomain ? (error as NSError).code : nil
            failure = code == kSMErrorInvalidSignature ? String(localized: "This copy of Rick is not team signed, so macOS refuses the helper.") : error.localizedDescription
            RickLog.error("Could not register the lid helper: \(error.localizedDescription)")
        }
        refresh()
    }

    func uninstall() async {
        failure = nil
        await Self.unregister()
        refresh()
    }

    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }

    nonisolated static func unregister() async {
        guard !TestRun.isolated else { return }
        do { try await service.unregister() } catch { RickLog.error("Could not unregister the lid helper: \(error.localizedDescription)") }
    }
}
