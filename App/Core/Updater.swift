import AppKit
import RHome
import Sparkle
import SwiftUI

/// Sparkle's updater. A build without an appcast URL and public key (every local build) never creates one, so it starts nothing, offers no menu item and Settings says why.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()

    private(set) var canCheck = false
    /// Why the last check, automatic or asked for, could not finish. Sparkle shows nothing for a failed automatic check, so Settings shows this.
    var failure: String? { feed.failure }
    @ObservationIgnored private let feed: UpdateFeedStatus
    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    var isEnabled: Bool { controller != nil }

    var automaticChecks = false { didSet { controller?.updater.automaticallyChecksForUpdates = automaticChecks } }

    private init() {
        let feed = UpdateFeedStatus()
        self.feed = feed
        let configured = ["SUFeedURL", "SUPublicEDKey"].allSatisfy { !((Bundle.main.object(forInfoDictionaryKey: $0) as? String) ?? "").isEmpty }
        controller = configured && !TestRun.isActive ? SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: feed, userDriverDelegate: nil) : nil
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

/// Sparkle holds its delegate weakly, so `Updater` keeps this alive for the app's lifetime.
@MainActor
@Observable
final class UpdateFeedStatus: NSObject, SPUUpdaterDelegate {
    private(set) var failure: String?

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        guard let error = error as NSError? else { failure = nil; return }
        let benign = [SUError.noUpdateError, .installationCanceledError].map { Int($0.rawValue) }
        failure = error.domain == SUSparkleErrorDomain && benign.contains(error.code) ? nil : error.localizedDescription
    }
}

struct CheckForUpdatesButton: View {
    private let updater = Updater.shared

    var body: some View {
        if updater.isEnabled { Button("Check for Updates…") { updater.check() }.disabled(!updater.canCheck) }
    }
}
