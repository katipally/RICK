import CoreLocation
import Foundation
import GRDB
import RHome
import Synchronization

/// Places the Mac stays at, from CoreLocation's visit monitoring: macOS reports an arrival and later a departure, with no continuous tracking. Stored as a rounded
/// coordinate (about 100 m) and the span of the stay. Coordinates are never sent to a geocoder, so a place is named only by a calendar location that overlaps the stay.
@MainActor
final class LocationVisits: NSObject, CLLocationManagerDelegate {
    struct Visit: Sendable { var key: String; var arrival: Date; var departure: Date? }

    private struct State {
        var status = CLAuthorizationStatus.notDetermined
        var monitoring = false
        var onVisit: (@Sendable (Visit) -> Void)?
    }

    private let manager = CLLocationManager()
    private nonisolated let state = Mutex(State())

    override init() {
        super.init()
        manager.delegate = self
        let current = manager.authorizationStatus
        state.withLock { $0.status = current }
    }

    nonisolated var status: CLAuthorizationStatus { state.withLock(\.status) }

    nonisolated var granted: Bool { status == .authorizedAlways }

    /// Starts watching for visits, asking for permission first when it has not been asked. Does nothing when it is refused.
    func start(onVisit: @escaping @Sendable (Visit) -> Void) {
        state.withLock { $0.onVisit = onVisit }
        if manager.authorizationStatus == .notDetermined { manager.requestAlwaysAuthorization() }
        beginIfAllowed()
    }

    func requestPermission() { manager.requestAlwaysAuthorization() }

    func stop() {
        state.withLock { $0.onVisit = nil; $0.monitoring = false }
        manager.stopMonitoringVisits()
    }

    private func beginIfAllowed() {
        guard manager.authorizationStatus == .authorizedAlways else { return }
        let begin = state.withLock { state -> Bool in
            defer { state.monitoring = true }
            return !state.monitoring && state.onVisit != nil
        }
        if begin { manager.startMonitoringVisits() }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        state.withLock { $0.status = status }
        Task { @MainActor in self.beginIfAllowed() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let found = Visit(key: Identifier.geo(latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude), arrival: visit.arrivalDate,
                          departure: visit.departureDate == .distantFuture ? nil : visit.departureDate)
        state.withLock { $0.onVisit }?(found)
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        RickLog.error("Location visits: \(error.localizedDescription)")
    }
}

extension SourceDatabase {
    /// Stores a stay, or lengthens it when its departure arrives. A stay that has not ended is stored as lasting until now.
    func record(_ visit: LocationVisits.Visit) async throws {
        let (start, end) = (Self.seconds(visit.arrival), Self.seconds(visit.departure ?? .now))
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO visits (start_ts, place_key, end_ts) VALUES (?, ?, ?) ON CONFLICT (start_ts, place_key) DO UPDATE SET end_ts = max(end_ts, excluded.end_ts)
                """, arguments: [start, visit.key, end])
        }
    }
}
