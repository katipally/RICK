import CryptoKit
import Foundation
import FoundationModels
import Observation
import RChat
import RHome

/// A durable fact the screen suggested, waiting for the person to save or dismiss it. `quote` is the screen's own redacted wording and becomes the memory's source.
public struct ScreenMemoryCandidate: Sendable, Equatable, Codable, Identifiable {
    /// The digest item's id.
    public var id: String
    public var text: String
    public var quote: String
    public var bundleID: String
    public var appName: String
    /// When the quote was on screen.
    public var time: Date
    public var frameID: Int64?

    public init(id: String, text: String, quote: String, bundleID: String, appName: String, time: Date, frameID: Int64?) {
        self.id = id; self.text = text; self.quote = quote; self.bundleID = bundleID; self.appName = appName; self.time = time; self.frameID = frameID
    }
}

/// The review list under Memory > Suggestions. Nothing here is in Memory: Save writes through `MemoryStore.remember`, Dismiss closes the suggestion for good.
///
/// Kept in `screen-memory.json` under `~/.rick/proactive`, owner-only, so Delete All Data removes it. It holds at most `pendingLimit` suggestions, and, for what the person
/// saved or dismissed, only short hashes of the item id and the normalized text, at most `closedLimit` of them (oldest forgotten first), so the screen's words are not kept once answered.
@MainActor @Observable
public final class ScreenMemoryInbox {
    public static let pendingLimit = 100
    public static let closedLimit = 2_000

    private struct State: Codable {
        var pending: [ScreenMemoryCandidate] = []
        var closed: [String] = []
    }

    public private(set) var pending: [ScreenMemoryCandidate]
    /// Why the last Save did not save, in words for the person.
    public private(set) var error: String?
    /// Counts saves, so what lists memories knows to read them again.
    public private(set) var saves = 0
    @ObservationIgnored private var closed: [String]
    @ObservationIgnored private var closedSet: Set<String>
    @ObservationIgnored private let url: URL?
    @ObservationIgnored private let memory: MemoryStore?
    /// Runs after the list changes by an answer, so a waiting nudge about it can be withdrawn.
    @ObservationIgnored public var onAnswer: (() -> Void)?

    /// `url` nil keeps the list in memory only.
    public init(url: URL?, memory: MemoryStore?) {
        self.url = url
        self.memory = memory
        var state = State()
        if let url, let data = try? Data(contentsOf: url) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            do { state = try decoder.decode(State.self, from: data) } catch { RickLog.error("Could not read screen memory suggestions: \(error.localizedDescription)") }
        }
        pending = state.pending
        closed = state.closed
        closedSet = Set(state.closed)
    }

    public var canSave: Bool { memory != nil }

    /// Whether this item or this wording was already suggested, saved or dismissed. O(P) for P pending.
    public func knows(id: String, text: String) -> Bool {
        pending.contains { $0.id == id || Self.textKey($0.text) == Self.textKey(text) }
            || closedSet.contains(Self.idKey(id)) || closedSet.contains(Self.textKey(text))
    }

    /// Appends the candidates that are new, oldest dropped past `pendingLimit`, and says how many were new. O(P * N).
    @discardableResult
    public func add(_ candidates: [ScreenMemoryCandidate]) -> Int {
        var added = 0
        for candidate in candidates where !knows(id: candidate.id, text: candidate.text) {
            pending.append(candidate)
            added += 1
        }
        guard added > 0 else { return 0 }
        pending = Array(pending.suffix(Self.pendingLimit))
        persist()
        return added
    }

    /// The person said no. This id and wording never come back.
    public func dismiss(_ candidate: ScreenMemoryCandidate) {
        close(candidate, also: nil)
        error = nil
        onAnswer?()
    }

    /// Saves `text` (the person's edit, else the suggestion's own) to Memory with the screen's quote as its source. False, with `error` set, when the store refuses it.
    @discardableResult
    public func save(_ candidate: ScreenMemoryCandidate, as text: String? = nil) async -> Bool {
        guard let memory else { error = String(localized: "Memory is not available in this build."); return false }
        let fact = text ?? candidate.text
        do {
            try await memory.remember(fact, source: candidate.quote)
        } catch {
            self.error = error.localizedDescription
            return false
        }
        error = nil
        saves += 1
        close(candidate, also: fact)
        onAnswer?()
        return true
    }

    /// Drops the suggestions `hidden` names, such as those of an app excluded since they were found. They are not closed, so nothing about them is kept. O(P).
    public func purge(where hidden: (ScreenMemoryCandidate) -> Bool) {
        let before = pending.count
        pending.removeAll(where: hidden)
        guard pending.count < before else { return }
        persist()
        onAnswer?()
    }

    /// Drops every suggestion and what was answered, as when the data is erased.
    public func clear() {
        (pending, closed, closedSet, error) = ([], [], [], nil)
        persist()
    }

    private func close(_ candidate: ScreenMemoryCandidate, also text: String?) {
        pending.removeAll { $0.id == candidate.id }
        for key in [Self.idKey(candidate.id), Self.textKey(candidate.text)] + (text.map { [Self.textKey($0)] } ?? []) where closedSet.insert(key).inserted { closed.append(key) }
        if closed.count > Self.closedLimit {
            for old in closed.prefix(closed.count - Self.closedLimit) { closedSet.remove(old) }
            closed.removeFirst(closed.count - Self.closedLimit)
        }
        persist()
    }

    private func persist() {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(State(pending: pending, closed: closed)).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { RickLog.error("Could not save screen memory suggestions: \(error.localizedDescription)") }
    }

    private static func idKey(_ id: String) -> String { "i:" + digest(id) }

    /// The same wording in another case, spacing or punctuation is the same suggestion.
    private static func textKey(_ text: String) -> String { "t:" + digest(String(text.lowercased().filter { $0.isLetter || $0.isNumber })) }

    private static func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() }
}

@Generable
private struct DurableFact {
    @Guide(description: "The fact as one short sentence of at most 25 words, using only words from the text. Empty when the text states nothing lasting.")
    var fact: String
}

/// Finds durable facts in what the screen digest read, for the person to approve. It reads only digest items, which Apple's on-device model wrote and which quote the screen,
/// and the only model it may wake is Apple's, to shorten a long item. Nothing is saved here: items go to `ScreenMemoryInbox`, and the person decides.
@MainActor
public final class ScreenMemoryProducer {
    /// Shortens one long item to a one-line fact; nil when the model cannot or will not.
    public typealias Rewrite = @Sendable (String) async -> String?

    /// The kinds that describe something lasting. Deadlines, promises and open loops belong to the nudges for them.
    public static let kinds: Set<DigestItem.Kind> = [.person, .project, .other]
    public static let minimumConfidence = 0.6
    /// An item longer than this is shortened before it is offered.
    static let rewriteAbove = 160
    static let itemsPerPass = 20
    static let catchUp: TimeInterval = 24 * 3_600
    static let suggestionID = "screen-memory"
    static let openAction = "open"

    private let inbox: ScreenMemoryInbox
    private let proactive: ProactiveCenter
    private let memory: MemoryStore?
    private let isOn: @MainActor () -> Bool
    private let open: @MainActor () -> Void
    private let rewrite: Rewrite
    private let now: @Sendable () -> Date
    private var watching: Task<Void, Never>?

    /// `isOn` is the `proactive.screen_memory` gate with the master switch; `open` brings up Memory > Suggestions.
    public init(inbox: ScreenMemoryInbox, proactive: ProactiveCenter, memory: MemoryStore?, isOn: @escaping @MainActor () -> Bool, open: @escaping @MainActor () -> Void,
                rewrite: @escaping Rewrite = ScreenMemoryProducer.shorten, now: @escaping @Sendable () -> Date = { Date() }) {
        self.inbox = inbox
        self.proactive = proactive
        self.memory = memory
        self.isOn = isOn
        self.open = open
        self.rewrite = rewrite
        self.now = now
        inbox.onAnswer = { [weak proactive, weak inbox] in
            if inbox?.pending.isEmpty == true { proactive?.withdraw(id: Self.suggestionID) }
        }
    }

    /// Reads the last day of digest items once, then each batch as it is found, until `stop()`.
    public func start(digest: DigestService) {
        guard watching == nil else { return }
        let found = digest.newItems()
        watching = Task { [weak self] in
            if let self, let recent = try? await digest.items(since: now().addingTimeInterval(-Self.catchUp), kinds: Self.kinds, minConfidence: Self.minimumConfidence, limit: 100) {
                await consider(recent)
            }
            for await items in found {
                guard let self, !Task.isCancelled else { return }
                await consider(items)
            }
        }
    }

    public func stop() { watching?.cancel(); watching = nil }

    /// Keeps the items worth offering, adds them to the inbox and, when any are new, tells the nudge engine once. Does nothing while screen memory is off. O(N * (model + F)) for N items, F facts.
    public func consider(_ items: [DigestItem]) async {
        guard isOn(), let memory else { return }
        var kept: [ScreenMemoryCandidate] = []
        for item in items.prefix(Self.itemsPerPass) where Self.kinds.contains(item.kind) && item.confidence >= Self.minimumConfidence {
            guard !inbox.knows(id: item.id, text: item.text), let candidate = await candidate(from: item, memory: memory),
                  !inbox.knows(id: candidate.id, text: candidate.text), !kept.contains(where: { $0.text == candidate.text }) else { continue }
            kept.append(candidate)
        }
        guard isOn(), !Task.isCancelled, inbox.add(kept) > 0 else { return }
        proactive.submit(Self.suggestion(count: inbox.pending.count), perform: { [open] action in if action == Self.openAction { open() } })
    }

    static func suggestion(count: Int) -> Suggestion {
        Suggestion(id: suggestionID, kind: .memory, urgency: .low, confidence: 0.7,
                   title: count == 1 ? String(localized: "Rick noticed something worth remembering") : String(localized: "Rick noticed \(count) things worth remembering"),
                   detail: String(localized: "Seen on your screen. Nothing is saved unless you say so."), audience: .fyi,
                   actions: [.init(id: openAction, label: String(localized: "Review"), role: .primary)], pattern: "screen-memory")
    }

    private func candidate(from item: DigestItem, memory: MemoryStore) async -> ScreenMemoryCandidate? {
        let stated = item.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var fact = stated
        var support = item.quote
        if stated.count > Self.rewriteAbove, let short = await rewrite(stated), MemorySuggestions.isGrounded(short, in: stated + " " + item.quote) {
            (fact, support) = (short, stated + " " + item.quote)
        }
        guard MemorySuggestions.isGrounded(fact, in: support), let checked = try? MemoryStore.checked(fact: fact, source: item.quote),
              !MemorySuggestions.isKnown(checked.fact, among: await memory.search(checked.fact, limit: 5)) else { return nil }
        return ScreenMemoryCandidate(id: item.id, text: checked.fact, quote: checked.source, bundleID: item.bundleID, appName: item.appName, time: item.time, frameID: item.frameID)
    }

    /// Apple's on-device model, when it is ready and no chat turn needs it.
    @Sendable public static func shorten(_ text: String) async -> String? {
        guard AppleSystemModel.status.isAvailable, !FoundationChatModel.isRunning, OnDeviceGate.shared.isOpen else { return nil }
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: "Rewrite the text as one short sentence stating the lasting fact in it. Use only words from the text. Never add anything, and write nothing for a secret.")
        do {
            let fact = try await session.respond(to: text, generating: DurableFact.self, options: GenerationOptions(maximumResponseTokens: 80)).content.fact
            return fact.isEmpty ? nil : fact
        } catch { OnDeviceGate.shared.failed(error); return nil }
    }
}
