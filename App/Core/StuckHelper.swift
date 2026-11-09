import CryptoKit
import Foundation
import RHome
import RModels
import RTimeline
import RTools

/// Offers help when the timeline sees the same error come back. Detecting reads nothing beyond the redacted text the capture already holds; only a tap on Help looks at the screen.
@MainActor
final class StuckHelper {
    /// What Help needs from the error that was offered.
    struct Help: Equatable, Sendable {
        var frameID: Int64?
        var app: String
        var line: String
    }

    static let helpAction = "help"
    /// The pill is stale once the person has probably solved it or moved on.
    static let lifetime: TimeInterval = 1_200
    static let detailLimit = 120

    private let center: ProactiveCenter
    private let now: @Sendable () -> Date
    private let items: @MainActor () -> AsyncStream<[DigestItem]>?
    private let onHelp: @MainActor (Help) async -> Void
    private var task: Task<Void, Never>?
    private var offered: Set<String> = []

    init(center: ProactiveCenter, now: @escaping @Sendable () -> Date = { Date() }, items: @escaping @MainActor () -> AsyncStream<[DigestItem]>?,
         onHelp: @escaping @MainActor (Help) async -> Void) {
        self.center = center; self.now = now; self.items = items; self.onHelp = onHelp
    }

    var isRunning: Bool { task != nil }

    /// Follows Time Travel: listening while it captures, silent while it is off or paused.
    func apply(enabled: Bool) { if enabled { start() } else { stop() } }

    func start() {
        guard task == nil, let stream = items() else { return }
        task = Task { [weak self] in
            for await batch in stream {
                guard let self else { return }
                for item in batch { offer(item) }
            }
        }
    }

    /// Ends the subscription and takes back what it offered.
    func stop() {
        task?.cancel()
        task = nil
        for id in offered { center.withdraw(id: id) }
        offered = []
    }

    func offer(_ item: DigestItem) {
        guard let suggestion = Self.suggestion(for: item, now: now()) else { return }
        offered.insert(suggestion.id)
        let help = Help(frameID: item.frameID, app: item.appName, line: item.quote)
        center.submit(suggestion, perform: { [weak self] action in
            if action == Self.helpAction { await self?.onHelp(help) }
        })
    }

    // MARK: - Mapping

    /// Only a live stuck signal: a model-found error from a finished hour is not something the person is stuck on right now. O(length of the quote).
    static func suggestion(for item: DigestItem, now: Date) -> Suggestion? {
        guard item.kind == .error, item.id.hasPrefix("stuck-") else { return nil }
        let title = item.appName.isEmpty ? String(localized: "Stuck on this error?") : String(localized: "Stuck on this \(item.appName) error?")
        return Suggestion(id: item.id, kind: .stuck, urgency: .normal, confidence: confidence(count: item.count), title: title, detail: detail(item.quote),
                          links: .init(frameId: item.frameID.map(String.init)), expires: now.addingTimeInterval(lifetime),
                          actions: [.init(id: helpAction, label: String(localized: "Help"), role: .primary)], pattern: pattern(bundleID: item.bundleID, line: item.quote))
    }

    /// 0.7 at the 3 sightings that make a signal, rising 0.05 for each more up to 0.9.
    static func confidence(count: Int?) -> Double { 0.7 + min(0.2, 0.05 * Double(max(count ?? 3, 3) - 3)) }

    static func detail(_ line: String) -> String? {
        let one = line.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !one.isEmpty else { return nil }
        return one.count > detailLimit ? String(one.prefix(detailLimit)).trimmingCharacters(in: .whitespaces) + "…" : one
    }

    /// The app and the error with its numbers taken out, as a hash so the saved "Never" list holds no screen text.
    static func pattern(bundleID: String, line: String) -> String {
        let shape = line.lowercased().filter { !$0.isNumber }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "stuck:" + bundleID + ":" + SHA256.hash(data: Data(shape.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Help

    /// A chat on a local route answers on this Mac, so the question goes out at once. Any route that can leave the Mac waits in the composer, ready to send; the send then meets the same
    /// cloud gate as every other turn, which withholds the screenshot or asks first.
    static func sendsAtOnce(_ route: RoutePreference) -> Bool {
        if case .local = route { true } else { false }
    }

    static func question(app: String, line: String) -> String {
        app.isEmpty ? String(localized: "I keep hitting this error: \(line). Help me fix it.") : String(localized: "I keep hitting this error in \(app): \(line). Help me fix it.")
    }

    /// Opens the chat on a fresh conversation holding the frame and the question, through the same attachment path as "Ask Rick about this".
    static func ask(_ help: Help, core: RickCore, chat: ChatStore, openChat: () -> Void) async {
        var frame: FrameAttachment.Source?
        if let id = help.frameID { frame = await source(of: id, core: core) }
        openChat()
        chat.startConversation(asking: question(app: help.app, line: help.line), about: frame, sendNow: sendsAtOnce(core.routePreference))
    }

    private static func source(of id: Int64, core: RickCore) async -> FrameAttachment.Source? {
        guard let frame = try? await core.timelineStore?.frame(id: id) else { return nil }
        let image = await Task.detached(priority: .userInitiated) { await TimelineTool.cgImage(of: frame.image, maxEdge: Int(AttachmentLoader.maxImageDimension)) }.value
        let policy = FrameAttachPolicy(settings: core.settingsFile.value, ownBundleID: Bundle.main.bundleIdentifier)
        return FrameAttachment.Source(id: frame.id, time: frame.time, app: frame.app, image: image, stored: frame.image != .missing, allowed: policy.allows(frame))
    }
}
