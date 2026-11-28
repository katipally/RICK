import Contacts
import CoreLocation
import Foundation
import HealthKit
import RPhone

/// One coarse fix at a time. It asks iOS for When-In-Use access if that has not been asked, reads a single location and stops, so nothing tracks the phone in between.
/// The reply to `requestLocation` never comes while the app is not in use, so a wait ends after `patience`.
@MainActor
final class LocationFix: NSObject, CLLocationManagerDelegate {
    static let shared = LocationFix()
    private static let patience: Duration = .seconds(15)
    private static let promptPatience: Duration = .seconds(60)

    private let manager = CLLocationManager()
    private var waiting: CheckedContinuation<CLLocation, any Error>?
    private var timeout: Task<Void, Never>?
    private var asking: [CheckedContinuation<Void, Never>] = []
    private var askTimeout: Task<Void, Never>?
    /// Set by the Settings screen so it redraws when the person answers iOS's prompt.
    var changed: (@MainActor () -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    var status: CLAuthorizationStatus { manager.authorizationStatus }

    /// iOS shows its prompt, and answers, only while the app is in front, so otherwise the status stays as it is and the caller reads it as not granted. A prompt nobody answers ends after `promptPatience`.
    func requestAccess() async {
        guard status == .notDetermined, AppFocus.isActive else { return }
        await withCheckedContinuation { continuation in
            asking.append(continuation)
            askTimeout?.cancel()
            askTimeout = Task { [weak self] in
                try? await Task.sleep(for: Self.promptPatience)
                guard !Task.isCancelled else { return }
                self?.releaseAsking()
            }
            manager.requestWhenInUseAuthorization()
        }
    }

    private func releaseAsking() {
        askTimeout?.cancel()
        askTimeout = nil
        for continuation in asking { continuation.resume() }
        asking = []
    }

    func place() async throws -> CoarsePlace {
        await requestAccess()
        guard status == .authorizedWhenInUse || status == .authorizedAlways else { throw ContextError.denied("your location") }
        guard waiting == nil else { throw ContextError.unavailable("Location") }
        let fix: CLLocation = try await withCheckedThrowingContinuation { continuation in
            waiting = continuation
            timeout = Task { [weak self] in
                try? await Task.sleep(for: Self.patience)
                self?.finish(.failure(ContextError.unavailable("Location")))
            }
            manager.requestLocation()
        }
        return CoarsePlace(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude)
    }

    private func finish(_ result: Result<CLLocation, any Error>) {
        timeout?.cancel()
        timeout = nil
        guard let continuation = waiting else { return }
        waiting = nil
        continuation.resume(with: result)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            releaseAsking()
            changed?()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        Task { @MainActor in finish(.success(last)) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        Task { @MainActor in finish(.failure(ContextError.unavailable("Location"))) }
    }
}

struct LiveLocationReader: LocationReading {
    func current() async throws -> CoarsePlace { try await LocationFix.shared.place() }
}

/// Looks a name up in Contacts, at most `limit` matches and only the fields the tool shows. A limited selection (iOS 18) is honoured by the system.
struct LiveContactsReader: ContactResolving {
    func find(_ query: String, limit: Int) async throws -> [PhoneContact] {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: break
        case .notDetermined: guard (try? await CNContactStore().requestAccess(for: .contacts)) == true else { throw ContextError.denied("your contacts") }
        default: throw ContextError.denied("your contacts")
        }
        return try await Self.search(query, limit: limit)
    }

    /// Contacts reads synchronously, so it runs off the main actor.
    @concurrent private static func search(_ query: String, limit: Int) async throws -> [PhoneContact] {
        let keys: [any CNKeyDescriptor] = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactOrganizationNameKey as CNKeyDescriptor,
                                           CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor]
        let found = try CNContactStore().unifiedContacts(matching: CNContact.predicateForContacts(matchingName: query), keysToFetch: keys)
        return found.prefix(limit).map { card in
            PhoneContact(name: CNContactFormatter.string(from: card, style: .fullName) ?? card.organizationName, organization: card.organizationName,
                         phones: card.phoneNumbers.prefix(2).map { $0.value.stringValue }, emails: card.emailAddresses.prefix(2).map { $0.value as String })
        }
    }
}

/// Steps, sleep and resting heart rate from HealthKit: read only, a day at a time, and only the metric asked for.
struct LiveHealthReader: HealthReading {
    static func type(of metric: HealthMetric) -> HKObjectType {
        switch metric {
        case .steps: HKQuantityType(.stepCount)
        case .sleep: HKCategoryType(.sleepAnalysis)
        case .resting_heart_rate: HKQuantityType(.restingHeartRate)
        }
    }

    func read(_ metric: HealthMetric, days: Int) async throws -> [HealthDay] {
        guard HKHealthStore.isHealthDataAvailable() else { throw ContextError.unavailable("Health") }
        let store = HKHealthStore()
        do { try await store.requestAuthorization(toShare: [], read: [Self.type(of: metric)]) } catch { throw ContextError.denied("Health") }
        let calendar = Calendar.current, end = Date.now
        guard let start = calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: end)) else { return [] }
        let window = HKQuery.predicateForSamples(withStart: start, end: end)
        if metric == .sleep { return try await Self.sleep(store, window, calendar) }
        let steps = metric == .steps
        let query = HKStatisticsCollectionQueryDescriptor(predicate: .quantitySample(type: HKQuantityType(steps ? .stepCount : .restingHeartRate), predicate: window),
                                                          options: steps ? .cumulativeSum : .discreteAverage, anchorDate: start, intervalComponents: DateComponents(day: 1))
        let perMinute = HKUnit.count().unitDivided(by: .minute())
        return try await query.result(for: store).statistics().compactMap { day in
            (steps ? day.sumQuantity()?.doubleValue(for: .count()) : day.averageQuantity()?.doubleValue(for: perMinute)).map { HealthDay(day: day.startDate, value: $0) }
        }.reversed()
    }

    /// Hours asleep per day, counted on the day the person woke. Several sources (a watch and a phone) record the same night, so overlapping spans are merged first. O(n log n).
    private static func sleep(_ store: HKHealthStore, _ window: NSPredicate, _ calendar: Calendar) async throws -> [HealthDay] {
        let asleep = Set(HKCategoryValueSleepAnalysis.allAsleepValues.map(\.rawValue))
        let samples = try await HKSampleQueryDescriptor(predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: window)], sortDescriptors: [SortDescriptor(\.startDate)]).result(for: store)
        var nights: [Date: [DateInterval]] = [:]
        for sample in samples where asleep.contains(sample.value) { nights[calendar.startOfDay(for: sample.endDate), default: []].append(DateInterval(start: sample.startDate, end: sample.endDate)) }
        return nights.compactMap { day, spans in
            var merged: [DateInterval] = []
            for span in spans.sorted(by: { $0.start < $1.start }) {
                if let last = merged.last, span.start <= last.end { merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, span.end)) } else { merged.append(span) }
            }
            let hours = merged.reduce(0) { $0 + $1.duration } / 3600
            return hours > 0 ? HealthDay(day: day, value: hours) : nil
        }.sorted { $0.day > $1.day }
    }
}
