import AppKit
import RChat
import RToolsCore
import os

/// What Rick is doing right now, as a short title.
struct WorkingStatus: Equatable {
    var title: String
    /// Rick is working in an app, so the pill adds whose input it uses and how to take over.
    var onMac = false
    /// A tool step that has ended while its line stays up until the next step, the reply or the end of the turn; speech may take its place.
    var finished = false
    /// A step in Rick's browser, so the pill names the page it has open.
    var browsing = false

    static var thinking: WorkingStatus { WorkingStatus(title: String(localized: "Thinking", comment: "Working status while the model reasons")) }
    static var replying: WorkingStatus { WorkingStatus(title: String(localized: "Replying", comment: "Working status while the reply streams")) }
    /// Rick being heard takes the pill over from a status that names no step in progress.
    var yieldsToSpeech: Bool { self == .thinking || self == .replying || finished }

    private static let appNames = OSAllocatedUnfairLock(initialState: [String: String]())

    /// The name Finder shows for a bundle id such as `com.google.Chrome`; anything else, a name already, comes back unchanged. One lookup per id, O(1) after.
    static func displayName(ofApp app: String) -> String {
        guard app.contains("."), !app.contains(" ") else { return app }
        if let known = appNames.withLock({ $0[app] }) { return known }
        let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app).map { FileManager.default.displayName(atPath: $0.path) } ?? app
        appNames.withLock { $0[app] = name }
        return name
    }

    /// `text` with each bundle id that names an installed app swapped for the app's name. O(length of text), plus one lookup per new id.
    static func namingApps(in text: String) -> String {
        text.replacing(/\b[A-Za-z][\w-]*(?:\.[\w-]+){2,}\b/) { displayName(ofApp: String($0.output)) }
    }

    /// Tool names are the strings steps report through `ToolTrace`. Tools that report `"<action> <detail>"`
    /// drop the action word; tools whose argument is private text (mail, clipboard) show none. A driver tool reports its own line, worded by `DriverActivity` as the cursor pill words it.
    static func tool(_ name: String, argument: String) -> WorkingStatus {
        if DriverToolNames.all.contains(name) {
            let line = argument.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return WorkingStatus(title: line.isEmpty ? DriverActivity.line(name, [:]) : namingApps(in: line), onMac: true)
        }
        return WorkingStatus(title: ToolLabel.title(name: name, argument: argument, appName: displayName(ofApp:)), browsing: name == "browse")
    }

    /// The title, with the browser's page after it while browsing. The page is read when shown, since a page's title arrives after the step that opened it began.
    func title(page: String?) -> String {
        guard browsing, let page, !page.isEmpty else { return title }
        let clipped = page.count > ToolLabel.maxDetailLength ? String(page.prefix(ToolLabel.maxDetailLength - 1)) + "…" : page
        return String(localized: "\(title): \(clipped)", comment: "Working status: what Rick is doing, then its detail")
    }
}

extension WorkingStatus {
    /// `nil` means the event does not change what Rick is doing. Text is not here: whether it is the reply depends on the round, which `StatusFeed` tracks.
    init?(_ event: RickEvent) {
        switch event {
        case .turnStarted, .thinkingSnapshot: self = .thinking
        case .toolStarted(let name, _, _, let argument): self = .tool(name, argument: argument ?? "")
        default: return nil
        }
    }
}

/// What the pill says as one turn's events arrive. A turn is rounds of model text, each ending in tool calls or in the reply, and a round that ends in tools was only narration.
/// Once a step has run, its line stays up through narration and thinking until the next step starts or the reply streams.
struct StatusFeed {
    /// Long enough to read a line of three or four words, short enough that a turn of quick tool calls is not left behind.
    static let minimumShown = Duration.milliseconds(700)
    /// Narration before a tool call runs a sentence or two; text past this in one round is taken as the reply.
    static let replyLength = 120

    private(set) var shown: WorkingStatus?
    var hold = Self.minimumShown
    private var shownSince = ContinuousClock.now
    private var wanted: WorkingStatus?
    private var running = Set<String>()
    private var step: WorkingStatus?
    private var textLength = 0
    private var roundStart = 0

    /// The opening Thinking is a placeholder, so it counts as already held and the first real status replaces it at once.
    mutating func begin(at now: ContinuousClock.Instant) {
        (shown, shownSince, wanted, running, step, textLength, roundStart) = (WorkingStatus.thinking, now - hold, nil, [], nil, 0, 0)
    }

    /// Folds one event in. The result is how long the shown status must stay before `settle` can show a waiting one, nil when nothing waits. O(1) per event.
    mutating func apply(_ event: RickEvent, at now: ContinuousClock.Instant) -> Duration? {
        switch event {
        case .textSnapshot(let text):
            textLength = text.utf8.count
            roundStart = min(roundStart, textLength)
            if running.isEmpty, textLength - roundStart >= Self.replyLength { wanted = .replying }
        // A reaction shows on the message, not as a step.
        case .toolStarted(ReactTool.toolName, _, _, _), .toolFinished(ReactTool.toolName, _, _, _, _): break
        case .toolStarted(_, _, let id, _):
            running.insert(id ?? "")
            roundStart = textLength
            step = WorkingStatus(event)
            wanted = step
        case .toolFinished(_, let id, _, _, _):
            running.remove(id ?? "")
            if running.isEmpty, var ended = step { ended.finished = true; wanted = ended }
        case .thinkingSnapshot:
            if step == nil, shown != WorkingStatus.replying, wanted != WorkingStatus.replying { wanted = .thinking }
        default:
            wanted = WorkingStatus(event) ?? wanted
        }
        return settle(at: now)
    }

    /// Shows the waiting status once the shown one has had `hold`, and drops one that is already shown, so the same line is never announced twice.
    mutating func settle(at now: ContinuousClock.Instant) -> Duration? {
        guard let next = wanted else { return nil }
        if next == shown { wanted = nil; return nil }
        let remaining = hold - (now - shownSince)
        guard remaining <= .zero else { return remaining }
        (shown, shownSince, wanted) = (next, now, nil)
        return nil
    }
}
