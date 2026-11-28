import Contacts
import CoreLocation
import EventKit
import HealthKit
import Intents
import Observation
import RPhone
import UIKit

/// Where iOS stands on one source, apart from Rick's own switch for it.
enum OSAccess: Equatable {
    /// Nothing for iOS to ask: the system hands over what the person picks.
    case notNeeded
    case notAsked, allowed, limited, denied
    /// Health never says whether reading was refused, so after a request all Rick can say is that it asked.
    case asked
    case unavailable
}

/// The OS permission of each source in "What Rick can see", and the ask. A switch only means something once iOS agrees, so turning one on asks.
@MainActor @Observable
final class ContextAccessModel {
    private(set) var access: [ContextSource: OSAccess] = [:]

    init() { LocationFix.shared.changed = { [weak self] in Task { await self?.refresh() } } }

    func refresh() async {
        for source in ContextSource.allCases { access[source] = await Self.state(of: source) }
    }

    func request(_ source: ContextSource) async {
        switch source {
        case .calendar: _ = try? await EKEventStore().requestFullAccessToEvents()
        case .reminders: _ = try? await EKEventStore().requestFullAccessToReminders()
        case .location: await LocationFix.shared.requestAccess()
        case .contacts: _ = try? await CNContactStore().requestAccess(for: .contacts)
        case .steps, .sleep, .heartRate:
            if let metric = HealthMetric.allCases.first(where: { $0.source == source }), HKHealthStore.isHealthDataAvailable() {
                try? await HKHealthStore().requestAuthorization(toShare: [], read: [LiveHealthReader.type(of: metric)])
            }
        case .focus: _ = await INFocusStatusCenter.default.requestAuthorization()
        case .visualIntelligence: break
        }
        await refresh()
    }

    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    private static func state(of source: ContextSource) async -> OSAccess {
        switch source {
        case .calendar: events(EKEventStore.authorizationStatus(for: .event))
        case .reminders: events(EKEventStore.authorizationStatus(for: .reminder))
        case .location:
            switch LocationFix.shared.status {
            case .notDetermined: .notAsked
            case .authorizedWhenInUse, .authorizedAlways: .allowed
            default: .denied
            }
        case .contacts:
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .notDetermined: .notAsked
            case .authorized: .allowed
            case .limited: .limited
            default: .denied
            }
        case .steps, .sleep, .heartRate: await health(source)
        case .focus:
            switch INFocusStatusCenter.default.authorizationStatus {
            case .notDetermined: .notAsked
            case .authorized: .allowed
            default: .denied
            }
        case .visualIntelligence: .notNeeded
        }
    }

    private static func health(_ source: ContextSource) async -> OSAccess {
        guard let metric = HealthMetric.allCases.first(where: { $0.source == source }), HKHealthStore.isHealthDataAvailable() else { return .unavailable }
        let status = try? await HKHealthStore().statusForAuthorizationRequest(toShare: [], read: [LiveHealthReader.type(of: metric)])
        return status == .shouldRequest ? .notAsked : .asked
    }

    private static func events(_ status: EKAuthorizationStatus) -> OSAccess {
        switch status {
        case .fullAccess: .allowed
        case .writeOnly: .limited
        case .notDetermined: .notAsked
        default: .denied
        }
    }
}

/// Focus is a system setting, so Rick only reads whether one is on, and only when the person allowed that in "What Rick can see" and again for iOS. Nothing about the Focus leaves the phone.
enum FocusGate {
    static var isFocused: Bool {
        ContextConsent.shared.isOn(.focus) && INFocusStatusCenter.default.authorizationStatus == .authorized && INFocusStatusCenter.default.focusStatus.isFocused == true
    }
}
