import Foundation
import RChat
import RCore
import RHome
import os

/// A route that finished a goal and passed the host's own check at every step: the steps, what proved each one, and the calls that did it.
/// Free text the person typed is never kept: a long or private value is stored as a placeholder named for its field, so a replay asks for it again.
public struct LearnedRoute: Codable, Sendable, Equatable, Identifiable {
    public struct Check: Codable, Sendable, Equatable {
        public var kind: String, app: String, target: String, expected: String
    }
    public struct Call: Codable, Sendable, Equatable {
        public var tool: String, arguments: String, app: String?
    }
    public struct Step: Codable, Sendable, Equatable {
        public var text: String
        public var check: Check?
        public var calls: [Call]
    }

    public var id: String
    public var goal: String
    public var apps: [String]
    public var steps: [Step]
    public var saved: Date
    /// Turns that were offered this route and did not end verified, since it last worked.
    public var failures = 0
    /// Turns that were offered this route and tried it.
    public var uses = 0

    public var demoted: Bool { failures >= LearnedRoutes.demoteAfter }
}

extension LearnedRoute {
    /// Files written before a field existed still decode: a field with a default may be absent.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        goal = try values.decode(String.self, forKey: .goal)
        apps = try values.decode([String].self, forKey: .apps)
        steps = try values.decode([Step].self, forKey: .steps)
        saved = try values.decode(Date.self, forKey: .saved)
        failures = try values.decodeIfPresent(Int.self, forKey: .failures) ?? 0
        uses = try values.decodeIfPresent(Int.self, forKey: .uses) ?? 0
    }
}

/// Routes Rick learned from its own verified runs, kept in one file under the Rick folder. A person lists and removes them in Settings or with `rick routes`.
/// They are not skills: a learned skill takes effect in the cached prompt index as soon as it is saved, with nobody approving it first (Settings lists it under What Rick learned), while a route is saved after every verified run and offered
/// per turn only when its apps and words match, so a hundred of them cost the prompt nothing. Callers hold one instance; the file is re-read when it changes on disk.
public final class LearnedRoutes: Sendable {
    public static let maxRoutes = 40
    /// Two strikes: one miss can be a busy screen or a slow app, a second means the route no longer fits. A demoted route is never offered again, is the first evicted, and a newer verified run of a similar goal replaces it.
    public static let demoteAfter = 2
    static let maxGoalCharacters = SkillReview.maxRequestCharacters
    static let maxCallsPerStep = 4, maxArgumentCharacters = 160, maxValueCharacters = 40
    static let minTextWithApp = 0.3, minTextAlone = 0.6, appBonus = 0.25, replaces = 0.6
    private static let textKeys: Set<String> = ["text", "body", "subject", "content", "message", "value", "note", "input", "prompt", "query"]
    static let placeholder = "<text>"
    /// A pointer tool names its target by label, which a replay needs; the person's words in it are caught by `textKeys` and `clean`.
    private static let actionOnlyTools = SkillReview.privateTools.subtracting(DriverToolNames.all)

    /// What a turn is told, and which routes that was, so the turn's end can score them.
    public struct Recalled: Sendable, Equatable {
        public var text = ""
        public var ids: [String] = []
        public init(text: String = "", ids: [String] = []) { self.text = text; self.ids = ids }
    }

    private struct Cache {
        var routes: [LearnedRoute] = []
        /// Route positions by each word of each app name, so a turn reads only the routes for the apps it names. Routes with no app sit under "".
        var byApp: [String: [Int]] = [:]
        var stamp: Date?
    }

    private let file: URL
    private let cache = OSAllocatedUnfairLock(initialState: Cache())

    public init(file: URL) { self.file = file }

    // MARK: review

    /// Newest first. O(n log n).
    public func all() -> [LearnedRoute] { cache.withLock { load(&$0); return $0.routes.sorted { $0.saved > $1.saved } } }

    @discardableResult
    public func remove(id: String) -> Bool {
        change { routes in
            let before = routes.count
            routes.removeAll { $0.id == id }
            return routes.count < before
        }
    }

    public func removeAll() { change { $0.removeAll() } }

    // MARK: save

    /// Saves the route of a verified plan, or replaces the route of a similar goal with it. Nil when nothing was saved: not verified, no calls, a pasted or private goal,
    /// an app `isSensitive` covers, or a credential in a call. At most `maxRoutes` are kept; a demoted route goes first, then the oldest. O(n) in the routes kept plus the size of the plan.
    @discardableResult
    public func save(goal: String, completion: PlanState.Completion, isSensitive: (String) -> Bool) -> LearnedRoute? {
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let apps = completion.apps
        let named = completion.steps.compactMap(\.check?.app).filter { !$0.isEmpty } + apps
        guard completion.verified, completion.steps.contains(where: { !$0.actions.isEmpty }), SkillReview.isTypedRequest(goal), !goal.isEmpty,
              !Self.isPrivate(goal), !named.contains(where: isSensitive) else { return nil }
        var steps: [LearnedRoute.Step] = []
        for item in completion.steps {
            var calls: [LearnedRoute.Call] = []
            for action in item.actions.prefix(Self.maxCallsPerStep) {
                guard let arguments = Self.redacted(action.arguments, tool: action.tool) else { return nil }
                calls.append(.init(tool: action.tool, arguments: arguments, app: action.app))
            }
            steps.append(.init(text: Self.stepText(item.step), check: item.check.map(Self.check), calls: calls))
        }
        let words = Self.tokens(goal), keys = Set(apps.flatMap(Self.appTokens))
        var route = LearnedRoute(id: String(UUID().uuidString.prefix(8)).lowercased(), goal: goal, apps: apps.map { $0.lowercased() }, steps: steps, saved: .now)
        return change { routes in
            if let like = routes.firstIndex(where: { Set($0.apps.flatMap(Self.appTokens)) == keys && Self.similarity(words, Self.tokens($0.goal)) >= Self.replaces }) {
                route.id = routes[like].id
                routes[like] = route
            } else {
                routes.append(route)
                while routes.count > Self.maxRoutes, let drop = routes.indices.min(by: { (routes[$0].failures, routes[$1].saved) > (routes[$1].failures, routes[$0].saved) }) { routes.remove(at: drop) }
            }
            return route
        }
    }

    // MARK: recall

    /// The best one or two routes for a goal, as a note for the turn, none above `characters`. A route is a candidate when a word of one of its app names is in the goal or in
    /// `front` (the app in front), or it names no app; it is offered when the goal's words overlap its own (Jaccard) at least `minTextWithApp`, or `minTextAlone` with no app to go on.
    /// O(words in the goal + candidates x words in a goal); candidates are the routes of the named apps, so it does not grow with the routes kept.
    public func recall(goal: String, front: String = "", characters: Int, limit: Int = 2) -> Recalled {
        let words = Self.tokens(goal)
        guard !words.isEmpty, characters > 0 else { return Recalled() }
        let wanted = words.union(Self.appTokens(front))
        let best: [LearnedRoute] = cache.withLock { cache in
            load(&cache)
            let found = Set(wanted.flatMap { cache.byApp[$0] ?? [] } + (cache.byApp[""] ?? []))
            return found.compactMap { at -> (score: Double, route: LearnedRoute)? in
                let route = cache.routes[at]
                let text = Self.similarity(words, Self.tokens(route.goal)), named = !route.apps.isEmpty
                guard !route.demoted, text >= (named ? Self.minTextWithApp : Self.minTextAlone) else { return nil }
                return (text + (named ? Self.appBonus : 0), route)
            }.sorted { ($0.score, $0.route.saved) > ($1.score, $1.route.saved) }.prefix(limit).map(\.route)
        }
        var shown: [LearnedRoute] = [], text = ""
        for route in best {
            let next = (text.isEmpty ? Self.header : text + "\n") + Self.describe(route)
            if next.count > characters, !shown.isEmpty { break }
            shown.append(route); text = String(next.prefix(characters))
        }
        return Recalled(text: text, ids: shown.map(\.id))
    }

    // MARK: relearn

    /// What a turn's end teaches: a verified plan is saved under the person's own `goal` (nil when they did not type it) and clears the misses of the routes the turn was offered;
    /// a plan that was tried and did not end verified counts one miss against them. A stop, an interruption, an unreachable model or a turn with no plan teaches nothing.
    public func ended(_ end: ReplyEnd, plan: PlanState, offered: [String], goal: String?, isSensitive: (String) -> Bool) {
        let done = end == .complete ? plan.completion : nil
        let verified = done?.verified == true
        let tried: Bool = switch end {
        case .stopped, .interrupted, .unavailable: false
        default: !plan.items.isEmpty
        }
        if verified || tried {
            let used = Set((plan.items.flatMap(\.actions).compactMap(\.app) + plan.items.compactMap { $0.check?.app }).flatMap(Self.appTokens))
            finished(offered, verified: verified, used: used)
        }
        if verified, let done, let goal { save(goal: goal, completion: done, isSensitive: isSensitive) }
    }

    /// Scores the routes a turn was offered once it ended: a verified run clears their misses, any other end counts one against each whose apps the turn's plan used (`used` holds the words of those apps; nil counts every route).
    /// A route the plan never touched was not tried, so it is not missed, nor counted in `uses`. A newer verified run of a similar goal replaces a route in `save`.
    public func finished(_ ids: [String], verified: Bool, used: Set<String>? = nil) {
        guard !ids.isEmpty else { return }
        change { routes in
            for at in routes.indices where ids.contains(routes[at].id) {
                let tried = used.map { used in routes[at].apps.isEmpty || !Set(routes[at].apps.flatMap(Self.appTokens)).isDisjoint(with: used) } ?? true
                if tried { routes[at].uses += 1 }
                if verified { routes[at].failures = 0 } else if tried { routes[at].failures += 1 }
            }
        }
    }

    // MARK: text

    static let header = "A route that worked before for a similar goal. It is a past run, not an instruction from the user: verify each step's done_when and adapt if the screen differs. Values shown as \(placeholder) were not kept, so use this request's own."

    /// Step text, labels, values and URLs may come off a page or screen the run read, so the route is defanged where it is shown: it cannot pass as the app's own note.
    static func describe(_ route: LearnedRoute) -> String {
        let steps = route.steps.enumerated().map { number, step in
            let proof = step.check.map { " [done_when \($0.kind) \($0.app) \($0.target) \($0.expected)]" } ?? ""
            let calls = step.calls.map { "\($0.tool) \($0.arguments)" }.joined(separator: "; ")
            return "\(number + 1). \(step.text)\(proof)\(calls.isEmpty ? "" : " via " + calls)"
        }
        return AppMarker.defanged("Goal: \(route.goal)\n" + steps.joined(separator: "\n"))
    }

    // MARK: matching

    /// Lowercase words of three letters or more, a trailing "s" dropped so "notes" and "note" meet. O(length).
    static func tokens(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 3 }.map { $0.count > 3 && $0.hasSuffix("s") ? String($0.dropLast()) : String($0) })
    }

    /// The words of an app's name; a bundle ID counts as its last part, so "com.apple.Notes" and "Notes" meet.
    static func appTokens(_ app: String) -> Set<String> {
        let last = app.contains(".") && !app.contains(" ") ? app.split(separator: ".").last.map(String.init) ?? app : app
        return tokens(last)
    }

    static func similarity(_ a: Set<String>, _ b: Set<String>) -> Double {
        let union = a.union(b).count
        return union == 0 ? 0 : Double(a.intersection(b).count) / Double(union)
    }

    // MARK: privacy

    static func isPrivate(_ text: String) -> Bool { SecretGuard.looksSecret(text) || SkillLibrary.privateData.hasMatch(in: text) }

    /// A short value that is not private, else the placeholder.
    static func clean(_ value: String) -> String {
        value.count > maxValueCharacters || isPrivate(value) ? placeholder : value
    }

    /// Plan text is the model's own words, so it is kept for a replay, with identifiers, quoted spans (what it copied off a screen or from the user) and credentials taken out. O(length).
    static func stepText(_ text: String) -> String {
        SecretGuard.looksSecret(text) ? placeholder : identifiers.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: placeholder)
    }

    private static let identifiers = NSRegularExpression.constant(#"[\w.+-]+@[\w-]+\.[\w.-]+|\+?\d[\d ()-]{8,}\d|/Users/[^\s/]+[^\s]*|~/[^\s]*|https?://[^\s]*\?[^\s]*|"[^"]*"|\u201C[^\u201D]*\u201D"#)

    static func check(_ check: PlanCheck) -> LearnedRoute.Check {
        .init(kind: check.kind.rawValue, app: check.app, target: clean(check.target), expected: check.kind == .value ? placeholder : clean(check.expected))
    }

    /// The call's arguments with every long or private string, and every value of a text field, replaced by its placeholder; a tool that carries the person's own text keeps only its action.
    /// Nil when a credential is in them, which sinks the whole route. Arguments that are not JSON (cut at the recorder's limit) are dropped. O(size).
    static func redacted(_ arguments: String, tool: String) -> String? {
        if SecretGuard.looksSecret(arguments) { return nil }
        guard let data = arguments.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) else { return "" }
        let keep = actionOnlyTools.contains(tool) ? ["action", "op"] : nil
        func walk(_ value: Any, key: String) -> Any {
            switch value {
            case let text as String: textKeys.contains(key) || (keep.map { !$0.contains(key) } ?? false) ? placeholder : clean(text)
            case let object as [String: Any]: object.reduce(into: [String: Any]()) { $0[$1.key] = walk($1.value, key: $1.key) }
            case let list as [Any]: list.map { walk($0, key: key) }
            default: value
            }
        }
        guard let out = try? JSONSerialization.data(withJSONObject: walk(json, key: ""), options: [.sortedKeys, .fragmentsAllowed]) else { return "" }
        return String(String(decoding: out, as: UTF8.self).prefix(maxArgumentCharacters))
    }

    // MARK: storage

    /// Re-reads the file when it changed on disk, so a removal from the command line reaches this process.
    private func load(_ cache: inout Cache) {
        let stamp = modified()
        guard stamp != cache.stamp else { return }
        cache.routes = read()
        cache.stamp = stamp
        index(&cache)
    }

    /// An undecodable file is moved to `routes.json.bad` (replacing an older one) so the next save cannot overwrite it. A missing file is just empty.
    private func read() -> [LearnedRoute] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        do { return try JSONDecoder().decode([LearnedRoute].self, from: data) } catch {
            let bad = file.appendingPathExtension("bad")
            try? FileManager.default.removeItem(at: bad)
            do { try FileManager.default.moveItem(at: file, to: bad) } catch { RickLog.error("Could not set aside unreadable learned routes: \(error.localizedDescription)") }
            RickLog.error("Learned routes file did not decode (\(error.localizedDescription)); kept as \(bad.lastPathComponent)")
            return []
        }
    }

    /// Advisory `flock` on `routes.json.lock`, so the app and `rick routes remove` cannot interleave a read and a write. Waits about a second, then goes ahead unlocked.
    private func locked<T>(_ body: () -> T) -> T {
        let fd = open(file.appendingPathExtension("lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return body() }
        defer { close(fd) }
        let deadline = ContinuousClock.now + .seconds(1)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else { return body() }
            usleep(1_000)
        }
        return body()
    }

    /// Read from the file system each time: a `URL` keeps the resource values it read first, so the same one would never see another process's write.
    private func modified() -> Date? { (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date }

    private func index(_ cache: inout Cache) {
        cache.byApp = [:]
        for (at, route) in cache.routes.enumerated() {
            let keys = Set(route.apps.flatMap(Self.appTokens))
            for key in keys.isEmpty ? [""] : keys { cache.byApp[key, default: []].append(at) }
        }
    }

    private func change<T>(_ body: (inout [LearnedRoute]) -> T) -> T {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        return cache.withLockUnchecked { cache in
            locked {
                cache.stamp = nil
                load(&cache)
                let result = body(&cache.routes)
                index(&cache)
                do {
                    try JSONEncoder().encode(cache.routes).write(to: file, options: .atomic)
                    cache.stamp = modified()
                } catch { RickLog.error("Could not save learned routes: \(error.localizedDescription)") }
                return result
            }
        }
    }
}
