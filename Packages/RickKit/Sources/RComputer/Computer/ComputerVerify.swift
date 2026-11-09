import CoreGraphics
import Foundation
import RChat

enum PredicateStatus: String, Sendable { case satisfied, unsatisfied, unknown }

enum UnknownReason: String, Sendable {
    case invalidPredicate = "invalid_predicate"
    case unsupportedPredicate = "unsupported_predicate"
    case untrustedSource = "untrusted_source"
    case multiMatch = "multi_match"
    case targetMissing = "target_missing"
    case observationUnavailable = "observation_unavailable"
    case stabilityUnproven = "stability_unproven"
}

struct PredicateOutcome: Sendable, Equatable {
    var index: Int
    var status: PredicateStatus
    var reason: UnknownReason?
    var observed: String?

    var json: JSONValue {
        var fields: [String: JSONValue] = ["index": .int(index), "status": .string(status.rawValue)]
        fields["unknown_reason"] = reason.map { .string($0.rawValue) } ?? .null
        fields["observed_json"] = observed.map { .string($0) } ?? .null
        return .object(fields)
    }

    static func aggregate(_ outcomes: [PredicateOutcome]) -> PredicateStatus {
        if outcomes.contains(where: { $0.status == .unsatisfied }) { return .unsatisfied }
        return outcomes.contains { $0.status == .unknown } ? .unknown : .satisfied
    }
}

/// One look at a window: the window as `list_windows` reports it and the elements as `get_window_state` reports them.
struct StateObservation: Sendable {
    var window: JSONValue?
    var elements: [JSONValue]?
    /// False when the tree is a stand-in, such as an empty read of a window the system would not describe.
    var trusted = false
    /// A walk never proves it saw everything, so an absent element stays unknown. The helper answers the same.
    var complete = false
}

/// Predicates over a window and its elements, as the helper's `verify_state` evaluates them. Unknown never means success: what a read cannot
/// prove, such as absence in a partial tree or the value of a web page, is reported unknown with its reason.
enum StateVerifier {
    static let maxPredicates = 8
    static let defaultTimeoutMillis = 5000
    static let maxTimeoutMillis = 10_000
    static let defaultStableSamples = 2
    static let maxStableSamples = 5
    static let pollInterval = Duration.milliseconds(100)
    private static let observedLimit = 2000
    private static let ancestorLimit = 32

    /// O(predicates * elements), at most `maxPredicates` passes over one read.
    static func evaluate(_ expect: [JSONValue], _ observation: StateObservation) -> [PredicateOutcome] {
        expect.enumerated().map { index, predicate in
            let result: (PredicateStatus, UnknownReason?, JSONValue?)
            switch (predicate["window"], predicate["element"]) {
            case (let window?, nil): result = evaluateWindow(window, observation.window)
            case (nil, let element?): result = evaluateElement(element, observation)
            default: result = (.unknown, .invalidPredicate, nil)
            }
            return PredicateOutcome(index: index, status: result.0, reason: result.1, observed: result.2.map(clipped))
        }
    }

    static func invalidPredicate(_ expect: [JSONValue]) -> String? {
        for (index, predicate) in expect.enumerated() {
            guard let element = predicate["element"] else { continue }
            if element["exists"] == .bool(false) {
                return "verify_state predicate \(index) element.exists=false is unsupported because element snapshots are not exhaustive"
            }
            for name in ["role", "label_contains"] where element["selector"]?[name]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                return "verify_state predicate \(index) selector \(name) must not be empty"
            }
        }
        return nil
    }

    static func unavailable(_ count: Int, _ error: String) -> [PredicateOutcome] {
        (0..<count).map { PredicateOutcome(index: $0, status: .unknown, reason: .observationUnavailable, observed: clipped(.object(["error": .string(error)]))) }
    }

    // MARK: Windows

    private static func evaluateWindow(_ predicate: JSONValue, _ window: JSONValue?) -> (PredicateStatus, UnknownReason?, JSONValue?) {
        let expectedExists: Bool? = if case .bool(let flag)? = predicate["exists"] { flag } else { nil }
        let expectedBounds = predicate["bounds"]
        guard expectedExists != nil || expectedBounds != nil else { return (.unknown, .invalidPredicate, nil) }
        if let expectedExists, expectedExists != (window != nil) { return (.unsatisfied, nil, .object(["exists": .bool(window != nil)])) }
        guard let window else {
            return expectedExists == false && expectedBounds == nil ? (.satisfied, nil, .object(["exists": .bool(false)])) : (.unknown, .targetMissing, .object(["exists": .bool(false)]))
        }
        guard let expectedBounds else { return (.satisfied, nil, .object(["exists": .bool(true), "bounds": window["bounds"] ?? .null])) }
        let keys = ["x", "y", "width", "height"]
        let seen = keys.map { window["bounds"]?[$0]?.double }
        let wanted = keys.map { expectedBounds[$0]?.double }
        guard !seen.contains(where: { $0 == nil }), !wanted.contains(where: { $0 == nil }) else {
            return (.unknown, .unsupportedPredicate, .object(["exists": .bool(true)]))
        }
        let tolerance = expectedBounds["tolerance_px"]?.double ?? 1
        let observed: JSONValue = .object(["exists": .bool(true), "bounds": window["bounds"] ?? .null])
        let off = zip(seen, wanted).contains { abs(($0 ?? 0) - ($1 ?? 0)) > tolerance }
        return (off ? .unsatisfied : .satisfied, nil, observed)
    }

    // MARK: Elements

    private static func evaluateElement(_ predicate: JSONValue, _ observation: StateObservation) -> (PredicateStatus, UnknownReason?, JSONValue?) {
        let selector = predicate["selector"]
        let role = selector?["role"]?.string, label = selector?["label_contains"]?.string
        if predicate["exists"] == .bool(false) || (role == nil && label == nil) || role?.trimmingCharacters(in: .whitespaces).isEmpty == true
            || label?.trimmingCharacters(in: .whitespaces).isEmpty == true { return (.unknown, .invalidPredicate, nil) }
        guard observation.window != nil else { return (.unknown, .targetMissing, .object(["window_exists": .bool(false)])) }
        guard observation.trusted else { return (.unknown, .untrustedSource, nil) }
        guard let elements = observation.elements else { return (.unknown, .observationUnavailable, nil) }

        let wantedRole = role.map(normalizedRole), needle = label?.lowercased()
        let hits = elements.filter { element in
            if let wantedRole, element["role"]?.string.map(normalizedRole) != wantedRole { return false }
            if let needle, element["label"]?.string?.lowercased().contains(needle) != true { return false }
            return true
        }
        // A control's caption is usually a display-only row beside it, so the control wins when both match.
        let addressable = hits.filter { $0["display_only"] != .bool(true) }
        let matches = addressable.isEmpty ? hits.filter { $0["display_only"] == .bool(true) } : addressable
        let byIndex = Dictionary(elements.compactMap { element in element["element_index"]?.integer.map { ($0, element) } }, uniquingKeysWith: { first, _ in first })

        if matches.isEmpty {
            let untrustedRegion = elements.contains { inWebArea($0, byIndex) }
            if !observation.complete || untrustedRegion {
                let observed: JSONValue = .object(["matches": .int(0), "elements_complete": .bool(observation.complete), "contains_untrusted_region": .bool(untrustedRegion)])
                return (.unknown, untrustedRegion ? .untrustedSource : .observationUnavailable, observed)
            }
            return predicate["exists"] == .bool(true) ? (.unsatisfied, nil, .object(["matches": .int(0)])) : (.unknown, .targetMissing, .object(["matches": .int(0)]))
        }
        let trusted = matches.filter { !inWebArea($0, byIndex) }
        guard !trusted.isEmpty else { return (.unknown, .untrustedSource, .object(["matches": .int(matches.count)])) }
        let checks: [(field: String, wanted: JSONValue?)] = [("value", predicate["value_equals"]), ("enabled", predicate["enabled"]), ("selected", predicate["selected"]),
                                                              ("bold", predicate["bold"]), ("italic", predicate["italic"])]
        let asked = checks.filter { $0.wanted != nil }
        if trusted.count > 1 { return asked.isEmpty ? (.satisfied, nil, .object(["matches": .int(trusted.count)])) : (.unknown, .multiMatch, .object(["matches": .int(trusted.count)])) }
        let element = trusted[0]
        for (field, wanted) in asked {
            guard let actual = element[field] else { return (.unknown, .unsupportedPredicate, projection(element)) }
            if actual != wanted { return (.unsatisfied, nil, projection(element)) }
        }
        return (.satisfied, nil, projection(element))
    }

    /// `AXPushButton` and `button` name one role; so do `AXTabItem` and `tab`.
    static func normalizedRole(_ role: String) -> String {
        let letters = role.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }.map { Character($0).lowercased() }.joined()
        let bare = letters.hasPrefix("ax") ? String(letters.dropFirst(2)) : letters
        switch bare {
        case "pushbutton": return "button"
        case "pagetab", "tabitem": return "tab"
        default: return bare
        }
    }

    /// Page content reports its own state, which no accessibility read can vouch for.
    private static func inWebArea(_ element: JSONValue, _ byIndex: [Int: JSONValue]) -> Bool {
        var current: JSONValue? = element
        for _ in 0..<ancestorLimit {
            guard let node = current else { return false }
            if node["in_web_content"] == .bool(true) { return true }
            let role = (node["role"]?.string ?? "").lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: " ", with: "")
            if role.contains("webarea") || role.contains("document") || role == "embedded" { return true }
            current = node["parent_index"]?.integer.flatMap { byIndex[$0] }
        }
        return false
    }

    private static func projection(_ element: JSONValue) -> JSONValue {
        let keys = ["element_index", "role", "label", "value", "enabled", "selected", "format", "display_only", "frame"]
        return .object(Dictionary(uniqueKeysWithValues: keys.compactMap { key in element[key].map { (key, $0) } }))
    }

    private static func clipped(_ value: JSONValue) -> String {
        let text = value.json
        return text.count > observedLimit ? String(text.prefix(observedLimit - 3)) + "..." : text
    }
}

extension RickComputerDriver {
    /// Polls until every predicate holds for `stable_samples` reads in a row, or the timeout runs out. Reads never publish a snapshot,
    /// so verifying does not stale the tokens a caller holds.
    func verifyState(_ args: ComputerArguments) async throws -> JSONValue {
        guard let pid = args.pid, pid > 0, let window = args.int("window_id"), window > 0 else {
            throw ComputerRefusal("invalid_arguments", "verify_state needs pid and window_id; call list_windows for them.", next: "list_windows")
        }
        let expect = args.values["expect"]?.array ?? []
        guard (1...StateVerifier.maxPredicates).contains(expect.count) else { return ComputerReply.failure("verify_state requires between 1 and \(StateVerifier.maxPredicates) predicates") }
        let timeout = args.int("timeout_ms") ?? StateVerifier.defaultTimeoutMillis
        guard (0...StateVerifier.maxTimeoutMillis).contains(timeout) else { return ComputerReply.failure("verify_state timeout_ms must be between 0 and \(StateVerifier.maxTimeoutMillis)") }
        let samplesAsked = args.int("stable_samples")
        guard samplesAsked.map({ (1...StateVerifier.maxStableSamples).contains($0) }) ?? true else { return ComputerReply.failure("verify_state stable_samples must be between 1 and \(StateVerifier.maxStableSamples)") }
        guard timeout > 0 || (samplesAsked ?? 1) == 1 else { return ComputerReply.failure("verify_state timeout_ms=0 requires stable_samples=1 because only one sample is possible") }
        if let message = StateVerifier.invalidPredicate(expect) { return ComputerReply.failure(message) }
        let stableSamples = timeout == 0 ? 1 : samplesAsked ?? StateVerifier.defaultStableSamples
        let wantElements = expect.contains { $0["element"] != nil }

        let clock = ContinuousClock(), started = clock.now, deadline = started + .milliseconds(timeout)
        var samples = 0, run = 0, stable = false
        var outcomes: [PredicateOutcome] = []
        while true {
            samples += 1
            do { outcomes = StateVerifier.evaluate(expect, try await observe(pid: pid, window: window, elements: wantElements)) }
            catch is CancellationError { throw CancellationError() }
            catch { outcomes = StateVerifier.unavailable(expect.count, error.localizedDescription) }
            run = PredicateOutcome.aggregate(outcomes) == .satisfied ? run + 1 : 0
            if run >= stableSamples { stable = true; break }
            guard timeout > 0, clock.now < deadline else { break }
            try await Task.sleep(for: min(StateVerifier.pollInterval, clock.now.duration(to: deadline)))
        }
        if PredicateOutcome.aggregate(outcomes) == .satisfied, !stable {
            outcomes = outcomes.map { outcome in
                var outcome = outcome
                if outcome.status == .satisfied { outcome.status = .unknown; outcome.reason = .stabilityUnproven }
                return outcome
            }
        }
        let status = PredicateOutcome.aggregate(outcomes)
        let elapsed = Int(started.duration(to: clock.now) / .milliseconds(1))
        var images: [Data] = []
        if args.bool("include_screenshot") == true, let shot = try? await host.capture(window, args.int("max_image_dimension")) { images = [shot.png] }
        return ComputerReply.success("verify_state: \(status.rawValue) after \(samples) sample(s) in \(elapsed) ms",
                                     ["status": .string(status.rawValue), "stable": .bool(stable), "elapsed_ms": .int(elapsed), "samples": .int(samples),
                                      "predicates": .array(outcomes.map(\.json))], images: images)
    }

    private static let verifyMaxElements = 1000

    func observe(pid: pid_t, window: Int, elements wanted: Bool) async throws -> StateObservation {
        let records = host.windows()
        let record = records.first { $0.windowID == window && $0.pid == pid }
        var observation = StateObservation(window: record?.json)
        guard record != nil, wanted else { return observation }
        guard ax.isTrusted else { throw SoftFailure(ComputerPermissions.accessibilityMessage) }
        var options = TreeOptions()
        options.maxElements = Self.verifyMaxElements
        let app = ax.application(pid: pid), walkOptions = options
        let seconds = Double(options.timeoutMillis) * 2 / 1000 + 5
        guard let walk = try await bounded(seconds, { TreeWalker.walk(application: app, window: window, options: walkOptions, owner: { .samePid }) }) else {
            throw SoftFailure("The accessibility walk for pid \(pid) did not return in time.")
        }
        observation.elements = walk.nodes.map { Self.entry($0, snapshot: nil, pixelFrame: nil) }
        observation.trusted = (walk.scope?.isMatched ?? true) && Self.degradation(walk) == nil
        return observation
    }
}
