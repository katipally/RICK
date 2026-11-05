import AppKit
import RHome
import Sparkle
import SwiftUI

/// Sparkle's updater. A build without an appcast URL and public key (every local build) never creates one, so it starts nothing and offers no menu item.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()

    private(set) var canCheck = false
    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    var isEnabled: Bool { controller != nil }

    var automaticChecks = false { didSet { controller?.updater.automaticallyChecksForUpdates = automaticChecks } }

    private init() {
        let configured = ["SUFeedURL", "SUPublicEDKey"].allSatisfy { !((Bundle.main.object(forInfoDictionaryKey: $0) as? String) ?? "").isEmpty }
        controller = configured && !TestRun.isActive ? SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil) : nil
        automaticChecks = controller?.updater.automaticallyChecksForUpdates ?? false
    }

    func start() {
        guard let controller, observation == nil else { return }
        controller.startUpdater()
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            guard let can = change.newValue else { return }
            Task { @MainActor in self?.canCheck = can }
        }
    }

    func check() { controller?.checkForUpdates(nil) }

    /// For an `NSMenu`. Add it after any loop that sets the menu's targets, because its target is Sparkle's controller, which also disables it while a check runs.
    func menuItem() -> NSMenuItem? {
        guard let controller else { return nil }
        let item = NSMenuItem(title: String(localized: "Check for Updates…"), action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
        item.target = controller
        return item
    }
}

struct CheckForUpdatesButton: View {
    private let updater = Updater.shared

    var body: some View {
        if updater.isEnabled { Button("Check for Updates…") { updater.check() }.disabled(!updater.canCheck) }
    }
}
