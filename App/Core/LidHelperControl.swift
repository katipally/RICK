import AppKit
import Observation
import RHome
import ServiceManagement

/// The admin helper that keeps a closed lid awake on battery. It is a root daemon, so the person approves it once in System Settings > General > Login Items.
@MainActor @Observable
final class LidHelperControl {
    enum State: Equatable { case notInstalled, needsApproval, ready, failed(String) }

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
        case .notFound: state = .failed(String(localized: "This build has no admin helper."))
        @unknown default: state = .failed(String(localized: "The admin helper is in an unknown state."))
        }
    }

    func install() {
        failure = nil
        do { try Self.service.register() } catch { failure = error.localizedDescription; RickLog.error("Could not register the lid helper: \(error.localizedDescription)") }
        refresh()
    }

    func uninstall() async {
        failure = nil
        await Self.unregister()
        refresh()
    }

    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }

    nonisolated static func unregister() async {
        do { try await service.unregister() } catch { RickLog.error("Could not unregister the lid helper: \(error.localizedDescription)") }
    }
}
