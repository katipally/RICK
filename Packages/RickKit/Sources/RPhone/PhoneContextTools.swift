import Foundation
import FoundationModels
import RChat
import RToolsCore

@Generable public enum LocationAction: String, Sendable { case here, near, places, save_place, forget_place }

@Generable public struct LocationArguments: Sendable {
    @Guide(description: "here: where the phone is, to about a kilometre. near: whether it is near a saved place. places: the saved names. save_place: remember where the phone is now under name. forget_place: remove a saved place") public var action: LocationAction
    @Guide(description: "near, save_place, forget_place: the place's name, such as home or work") public var name: String?
}

/// The phone's coarse place and the spots the person named. It reads only while the app is in use, rounds to about a kilometre and keeps no history.
public struct PhoneLocationTool: Tool, ReadOnlyCall {
    public let name = "location"
    public let description = "Where the user's phone is, to about a kilometre, and whether it is near a place they named, such as home. Use it only when the answer depends on where they are. save_place remembers where they are now under a name when they ask."
    let gate: ToolGate
    let context: PhoneContext

    public init(gate: ToolGate, context: PhoneContext) { self.gate = gate; self.context = context }

    public func isReadOnly(_ a: LocationArguments) -> Bool { a.action != .save_place && a.action != .forget_place }

    public func call(arguments a: LocationArguments) async throws -> String {
        try await gate.run(name, a.action.rawValue, a.name ?? "", ask: { try approval(a) }) {
            guard context.consent.isOn(.location) else { throw ContextError.off("location") }
            switch a.action {
            case .places:
                let names = context.places.all().map(\.name)
                return names.isEmpty ? "No places are saved yet." : "Saved places: " + names.joined(separator: ", ")
            case .forget_place:
                context.places.forget(try needName(a))
                return "Removed it."
            case .here, .near, .save_place:
                guard let reader = context.location else { throw ContextError.unavailable("Location") }
                let here = try await reader.current()
                switch a.action {
                case .save_place:
                    let saved = try needName(a)
                    try context.places.save(saved, at: here)
                    return "Saved this spot as \(saved)."
                case .near:
                    let wanted = try needName(a)
                    guard let spot = context.places.spot(named: wanted) else { return "No place called \(wanted) is saved. Ask the user to save it first." }
                    return here.distance(to: spot.place) <= NamedPlaces.nearMetres ? "Yes, the phone is near \(spot.name)." : "No, the phone is not near \(spot.name)."
                default:
                    let named = context.places.near(here)
                    return "About \(here.latitude), \(here.longitude), accurate to roughly a kilometre." + (named.isEmpty ? "" : " Near the saved place: " + named.joined(separator: ", ") + ".")
                }
            }
        }
    }

    private func needName(_ a: LocationArguments) throws -> String {
        guard let name = a.name.nonEmpty else { throw ChatError.invalidRequest("Give name.") }
        return name
    }

    private func approval(_ a: LocationArguments) throws -> ToolGate.Ask? {
        guard a.action == .save_place || a.action == .forget_place else { return nil }
        let place = try needName(a)
        return Ask(a.action == .save_place ? "Remember where this phone is now as “\(place)”" : "Forget the saved place “\(place)”", .reversibleWrite)
    }
}

@Generable public struct PhoneContactsArguments: Sendable {
    @Guide(description: "A name or part of one, such as Mom or Sam Lee") public var query: String
}

/// Turns a name into the person's contact details, so a message or call goes to the right one. Read only, at most five matches, at most two numbers and two addresses each.
public struct PhoneContactsTool: Tool, ReadOnlyCall {
    public static let limit = 5
    public let name = "contacts"
    public let description = "Looks up a person in the user's contacts by name and returns their numbers and email addresses. Use it to find who someone is or how to reach them."
    let gate: ToolGate
    let context: PhoneContext

    public init(gate: ToolGate, context: PhoneContext) { self.gate = gate; self.context = context }

    public func call(arguments a: PhoneContactsArguments) async throws -> String {
        try await gate.run(name, "find", Page.clip(a.query, 60), ask: { nil }) {
            guard context.consent.isOn(.contacts) else { throw ContextError.off("contacts") }
            guard let reader = context.contacts else { throw ContextError.unavailable("Contacts") }
            guard let query = a.query.nonEmpty else { throw ChatError.invalidRequest("Give query, a name to look up.") }
            let found = try await reader.find(query, limit: Self.limit)
            guard !found.isEmpty else { return "No contact matches \(query)." }
            return found.map { card in
                ([card.name] + [card.organization].filter { !$0.isEmpty } + card.phones + card.emails).joined(separator: " | ")
            }.joined(separator: "\n")
        }
    }
}

@Generable public enum HealthMetricName: String, Sendable { case steps, sleep, resting_heart_rate }

@Generable public struct HealthArguments: Sendable {
    @Guide(description: "Which measure to read. Only the ones the user turned on work") public var metric: HealthMetricName
    @Guide(description: "How many days back, 1 to 14. Default 7") public var days: Int?
}

/// Steps, sleep and resting heart rate from Health, read only and only for the metrics the person turned on. Nothing is written to Health and nothing is kept.
public struct PhoneHealthTool: Tool, ReadOnlyCall {
    public static let defaultDays = 7, mostDays = 14
    public let name = "health"
    public let description = "Reads the user's steps, hours asleep or resting heart rate per day from Health. Use it only when they ask about their activity, sleep or heart rate. It gives numbers and no medical advice."
    let gate: ToolGate
    let context: PhoneContext

    public init(gate: ToolGate, context: PhoneContext) { self.gate = gate; self.context = context }

    public func call(arguments a: HealthArguments) async throws -> String {
        let metric = HealthMetric(rawValue: a.metric.rawValue) ?? .steps
        return try await gate.run(name, metric.rawValue, "", ask: { nil }) {
            guard context.consent.isOn(metric.source) else { throw ContextError.off(metric.rawValue.replacingOccurrences(of: "_", with: " ")) }
            guard let reader = context.health else { throw ContextError.unavailable("Health") }
            let days = min(max(a.days ?? Self.defaultDays, 1), Self.mostDays)
            let found = try await reader.read(metric, days: days)
            guard !found.isEmpty else { return "Health has no \(metric.rawValue.replacingOccurrences(of: "_", with: " ")) recorded for those days." }
            return found.map { "\($0.day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(.autoupdatingCurrent))): \(Self.shown($0.value, metric))" }.joined(separator: "\n")
        }
    }

    static func shown(_ value: Double, _ metric: HealthMetric) -> String {
        switch metric {
        case .steps: "\(Int(value.rounded())) steps"
        case .sleep: String(format: "%.1f hours asleep", value)
        case .resting_heart_rate: "\(Int(value.rounded())) beats a minute"
        }
    }
}
