import Foundation
import MetricKit
import RHome

/// Keeps the crash, hang and CPU or disk-write reports macOS hands to Rick through MetricKit as JSON files under `~/.rick/logs/diagnostics`.
/// They are written and read on this Mac only. Nothing here touches the network.
@MainActor
enum Diagnostics {
    private static var listener: Task<Void, Never>?

    /// Starts listening for reports. Call once at launch; later calls do nothing. Does nothing under test.
    static func start(home: RickHome) {
        guard listener == nil, !TestRun.isActive else { return }
        let reports = DiagnosticReports(directory: home.diagnostics)
        let manager = MetricManager()
        listener = Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            for await report in manager.diagnosticReports {
                do {
                    try reports.save(encoder.encode(report))
                    RickLog.notice("Saved a diagnostic report")
                } catch { RickLog.error("Could not save a diagnostic report: \(error.localizedDescription)") }
            }
        }
    }
}
