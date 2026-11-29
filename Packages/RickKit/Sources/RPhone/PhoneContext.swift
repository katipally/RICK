import Foundation

/// A kind of personal context on this iPhone that Rick may read for a turn. Each one is a switch the person turns on, apart from the system's own permission, and is read only while a turn that needs it runs.
/// What a source returns goes to the model the person picked, which may run off the phone; the switch is the consent for that, and the screen "What Rick can see" says so beside each one.
public enum ContextSource: String, CaseIterable, Sendable, Identifiable {
    case calendar, reminders, location, contacts, steps, sleep, heartRate, focus, visualIntelligence

    public var id: String { rawValue }

    /// Calendar and Reminders were readable before there were switches, so they stay on until the person turns them off. Everything else starts off.
    public var defaultOn: Bool { self == .calendar || self == .reminders }

    /// Whether what the source reads reaches the model. Focus only decides whether Rick stays quiet, and stays on the phone.
    public var reachesModel: Bool { self != .focus }
}

/// The per-source switches, kept on this device in the App Group so the app and its extensions agree. Never synced: consenting to read this iPhone's location says nothing about another device.
public final class ContextConsent: @unchecked Sendable {
    public static let shared = ContextConsent()
    public static let suite = "group.com.katipally.rick"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = UserDefaults(suiteName: ContextConsent.suite) ?? .standard) { self.defaults = defaults }

    private static func key(_ source: ContextSource) -> String { "context." + source.rawValue }

    public func isOn(_ source: ContextSource) -> Bool { defaults.object(forKey: Self.key(source)) as? Bool ?? source.defaultOn }

    public func set(_ source: ContextSource, on: Bool) { defaults.set(on, forKey: Self.key(source)) }

    /// Whether any of the three health metrics is on, which is what makes the `health` tool exist.
    public var anyHealth: Bool { [ContextSource.steps, .sleep, .heartRate].contains(where: isOn) }
}

public enum ContextError: Error, LocalizedError, Equatable {
    case off(String), denied(String), unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .off(let what): "The user has not turned on \(what) for Rick, so nothing was read. Tell them they can in Settings, What Rick can see."
        case .denied(let what): "iOS has not given Rick access to \(what), so nothing was read. Tell the user they can allow it in Settings."
        case .unavailable(let what): "\(what) could not be read right now."
        }
    }
}

// MARK: location

/// Where the phone is, to about a kilometre: the coordinates are rounded to two decimals the moment they are read, and the exact fix is never kept.
public struct CoarsePlace: Sendable, Equatable, Codable {
    public static let decimals = 2.0
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        let scale = pow(10, Self.decimals)
        self.latitude = (latitude * scale).rounded() / scale
        self.longitude = (longitude * scale).rounded() / scale
    }

    /// Great-circle distance in metres by the haversine formula. O(1).
    public func distance(to other: CoarsePlace) -> Double {
        let radius = 6_371_000.0, toRadians = Double.pi / 180
        let (a, b) = (latitude * toRadians, other.latitude * toRadians)
        let (dLat, dLon) = ((other.latitude - latitude) * toRadians, (other.longitude - longitude) * toRadians)
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(a) * cos(b) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * radius * asin(min(1, h.squareRoot()))
    }
}

public protocol LocationReading: Sendable {
    /// The phone's place now, or throws `ContextError`. Reads only while the app is in use.
    func current() async throws -> CoarsePlace
}

/// Spots the person named, such as "home", kept on this device. A condition like "when I get home" compares the phone's coarse place to one of them.
public final class NamedPlaces: @unchecked Sendable {
    public struct Spot: Codable, Sendable, Equatable { public var name: String; public var place: CoarsePlace }

    public static let shared = NamedPlaces()
    /// Coarse coordinates cannot tell two doors apart, so "near" means within this many metres.
    public static let nearMetres = 1_500.0
    public static let limit = 20
    private static let key = "context.places"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = UserDefaults(suiteName: ContextConsent.suite) ?? .standard) { self.defaults = defaults }

    public func all() -> [Spot] {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Spot].self, from: $0) } ?? []
    }

    private func store(_ spots: [Spot]) { defaults.set(try? JSONEncoder().encode(spots), forKey: Self.key) }

    private static func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }

    public func spot(named name: String) -> Spot? { all().first { Self.same($0.name, name) } }

    /// Replaces a spot of the same name. Throws when `limit` spots are already kept.
    public func save(_ name: String, at place: CoarsePlace) throws {
        var spots = all().filter { !Self.same($0.name, name) }
        guard spots.count < Self.limit else { throw ContextError.unavailable("Rick keeps at most \(Self.limit) places, so this one") }
        spots.append(Spot(name: name, place: place))
        store(spots)
    }

    public func forget(_ name: String) { store(all().filter { !Self.same($0.name, name) }) }

    /// The names of the spots within `nearMetres` of `place`.
    public func near(_ place: CoarsePlace) -> [String] { all().filter { $0.place.distance(to: place) <= Self.nearMetres }.map(\.name) }
}

/// The hook a routine's "when I get home" condition calls. Nil means it could not be decided (the switch is off, iOS has not allowed it, the app is not in use or no place has that name),
/// which a caller must treat as "not yet" and never as an answer. It reads location only while the app is in use, so it can be answered when Rick is open and not from the background.
public enum PlaceCondition {
    public static func isNear(_ name: String, reader: any LocationReading, consent: ContextConsent = .shared, places: NamedPlaces = .shared) async -> Bool? {
        guard consent.isOn(.location), let spot = places.spot(named: name), let here = try? await reader.current() else { return nil }
        return here.distance(to: spot.place) <= NamedPlaces.nearMetres
    }
}

// MARK: contacts

public struct PhoneContact: Sendable, Equatable {
    public var name: String
    public var organization: String
    public var phones: [String]
    public var emails: [String]
    public init(name: String, organization: String = "", phones: [String] = [], emails: [String] = []) { self.name = name; self.organization = organization; self.phones = phones; self.emails = emails }
}

public protocol ContactResolving: Sendable {
    /// Contacts whose name matches `query`, at most `limit`, or throws `ContextError`.
    func find(_ query: String, limit: Int) async throws -> [PhoneContact]
}

// MARK: health

public enum HealthMetric: String, Sendable, CaseIterable { case steps, sleep, resting_heart_rate

    public var source: ContextSource {
        switch self {
        case .steps: .steps
        case .sleep: .sleep
        case .resting_heart_rate: .heartRate
        }
    }
}

/// One day of one metric: steps counted, hours asleep, or the resting heart rate in beats a minute.
public struct HealthDay: Sendable, Equatable {
    public var day: Date
    public var value: Double
    public init(day: Date, value: Double) { self.day = day; self.value = value }
}

public protocol HealthReading: Sendable {
    /// Up to `days` days ending today, newest first, with a day left out when nothing was recorded. Read only; throws `ContextError`.
    func read(_ metric: HealthMetric, days: Int) async throws -> [HealthDay]
}

/// What the phone's context tools read through. Each reader is nil on a platform or build that has none, and its tool is then not offered.
public struct PhoneContext: Sendable {
    public var consent: ContextConsent
    public var places: NamedPlaces
    public var location: (any LocationReading)?
    public var contacts: (any ContactResolving)?
    public var health: (any HealthReading)?

    public init(consent: ContextConsent = .shared, places: NamedPlaces = .shared, location: (any LocationReading)? = nil, contacts: (any ContactResolving)? = nil, health: (any HealthReading)? = nil) {
        self.consent = consent; self.places = places; self.location = location; self.contacts = contacts; self.health = health
    }
}
