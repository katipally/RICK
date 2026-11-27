import Foundation
import RChat
import RHome
import os

public enum Access: String, Sendable, CaseIterable { case calendar, reminders, contacts, accessibility, screenRecording }
public enum Grant: Sendable, Equatable { case granted, denied, notAsked }

/// Reads the closed list of things a live card may show, through the same stores and rules the tools use. Nothing here asks the person
/// or calls a model: a source with no grant, or a folder that would raise a system prompt, is simply not available.
public final class CardSources: Sendable {
    static let horizon: TimeInterval = 14 * 86_400
    package static let scanLimit = 20_000
    /// Folders macOS asks about on first use. Outside home, only /tmp is free of that.
    private static let askedAbout: Set<String> = ["desktop", "documents", "downloads", "library"]

    private let events: any EventStoring
    private let tasks: (any TaskStoring)?
    private let paths: FilePaths
    private let calendar: Calendar
    private let grant: @Sendable (Access) -> Grant
    let now: @Sendable () -> Date
    /// Folders already read once with the person present, so reading them again cannot raise a prompt.
    private let opened = OSAllocatedUnfairLock(initialState: Set<String>())
    private let control: OSAllocatedUnfairLock<(any SelfControlling)?>

    public init(events: any EventStoring, tasks: (any TaskStoring)? = nil, control: (any SelfControlling)? = nil, calendar: Calendar, now: @escaping @Sendable () -> Date,
                home: URL, protectedFolders: [URL], grant: @escaping @Sendable (Access) -> Grant) {
        self.events = events; self.control = OSAllocatedUnfairLock(initialState: control); self.tasks = tasks; self.calendar = calendar; self.now = now; self.grant = grant
        paths = FilePaths(home: home, protected: protectedFolders)
    }

    /// Where a card's setting controls read the live value. The app's own control needs the finished core, which is built after these sources, so it is handed over once it exists.
    public func readSettings(through control: any SelfControlling) { self.control.withLock { $0 = control } }

    /// Refuses a folder the files tool would not read, or would only read because the person did not name it: a card cannot show a path the model could not.
    /// `userWords` is what the person wrote this turn.
    public func vet(_ tree: WidgetTree, userWords: String) throws {
        var paths = paths
        paths.userWords = userWords
        for source in tree.sources where source.kind == .files {
            let folder = try paths.resolve(source.target)
            try paths.checkReadable(folder)
            guard paths.inWorkspace(folder) else {
                throw WidgetError("A files list can show ~/Rick or a folder the user wrote out by path in this message, and \(folder.path) is neither. Show less or ask the user for the folder.")
            }
        }
    }

    /// Nil when the source cannot be read right now. `opening` is for the read that happens in a turn, where the person is present and a first system prompt is their own doing.
    public func read(_ source: WidgetSource, opening: Bool = false) async -> SourceReading? {
        let at = now()
        switch source.kind {
        case .calendar:
            guard grant(.calendar) == .granted, let found = try? await events.events(from: at, to: at.addingTimeInterval(Self.horizon)) else { return nil }
            let next = found.filter { $0.end > at }
            return reading(next, { Self.item($0.title, [when($0.start, time: !$0.allDay), $0.location]) })
        case .reminders:
            guard grant(.reminders) == .granted, let found = try? await events.reminders(includeDone: false) else { return nil }
            let due = found.filter { $0.due != nil }.sorted { $0.due! < $1.due! }
            return reading(due, { r in Self.item(r.title, [r.due.map { when($0, time: r.dueHasTime) }, r.list]) })
        case .files:
            guard let folder = try? paths.resolve(source.target), (try? paths.checkReadable(folder)) != nil,
                  opening || !asksAbout(folder) || opened.withLock({ $0.contains(folder.path) }), let recent = recent(in: folder) else { return nil }
            opened.withLock { _ = $0.insert(folder.path) }
            return reading(recent, { Self.item($0.name + ($0.isFolder ? "/" : ""), [when($0.modified, time: true)]) })
        case .setting:
            guard let key = source.target, let spec = SettingsSchema.byKey[key], SettingControl.controllable(spec), let control = control.withLock({ $0 }),
                  let current = spec.read(from: await control.settings()), let value = SettingControl.controlValue(spec, current) else { return nil }
            return SourceReading(items: [], total: 0, value: value)
        case .task:
            guard let id = source.target.nonEmpty, let record = try? await tasks?.task(id) else { return nil }
            return SourceReading(items: [Self.item(record.goal, ["\(record.status.rawValue): \(Page.clip(record.progress, 160))"])], total: 1)
        }
    }

    private func reading<T>(_ all: [T], _ item: (T) -> WidgetNode.Item) -> SourceReading {
        SourceReading(items: all.prefix(WidgetLimits.sourceItems).map(item), total: all.count)
    }

    private static func item(_ title: String, _ details: [String?]) -> WidgetNode.Item {
        WidgetNode.Item(title: Page.clip(title.nonEmpty ?? "Untitled", 120), detail: Page.clip(details.compactMap { $0.nonEmpty }.joined(separator: ", "), 160).nonEmpty)
    }

    private func when(_ date: Date, time: Bool) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: time ? .shortened : .omitted, locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone))
    }

    private func asksAbout(_ folder: URL) -> Bool {
        let home = FilePaths.canonical(paths.home).path.lowercased() + "/", path = folder.path.lowercased() + "/"
        guard path.hasPrefix(home) else { return !(path.hasPrefix("/private/tmp/") || path.hasPrefix("/tmp/")) }
        return Self.askedAbout.contains(String(path.dropFirst(home.count).prefix { $0 != "/" }))
    }

    /// The newest first. Looks at no more than `scanLimit` entries, so a folder of millions costs the same as a large one: O(scan log scan).
    private func recent(in folder: URL) -> [(name: String, modified: Date, isFolder: Bool)]? {
        var failed = false
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants], errorHandler: { _, _ in failed = true; return false }) else { return nil }
        var found: [(name: String, modified: Date, isFolder: Bool)] = []
        for case let url as URL in walk {
            let values = try? url.resourceValues(forKeys: Set(keys))
            found.append((url.lastPathComponent, values?.contentModificationDate ?? .distantPast, values?.isDirectory == true))
            if found.count == Self.scanLimit { break }
        }
        return failed ? nil : found.sorted { $0.modified > $1.modified }
    }
}

/// Which settings a live card may show a control for.
package enum SettingControl {
    /// Whether a card may offer a control for this key: not one only the person may change, and not one another tool edits.
    package static func controllable(_ spec: SettingSpec) -> Bool {
        switch spec.gate {
        case .locked, .tool: false
        case .free, .confirmOn, .confirm: !SettingsSchema.looksSecret(spec.key)
        }
    }

    /// What a toggle, a stepper or a pick shows for `value`: on is 1, a number is itself, a choice is its place in the list. Nil for a shape that has no control.
    package static func controlValue(_ spec: SettingSpec, _ value: SettingValue) -> Double? {
        switch (spec.kind, value) {
        case (.bool, .bool(let on)): on ? 1 : 0
        case (.int, .int(let number)): Double(number)
        case (.choice(let options), .text(let current)): options.firstIndex(of: current).map(Double.init)
        default: nil
        }
    }
}

/// How often a card on screen reads again: soon after a change, then less and less often while nothing changes.
public struct RefreshPace: Sendable, Equatable {
    public static let first = Duration.seconds(15), longest = Duration.seconds(300)
    public private(set) var delay = first

    public init() {}

    public mutating func next(changed: Bool) -> Duration {
        delay = changed ? Self.first : min(delay * 2, Self.longest)
        return delay
    }
}

extension CardSources {
    /// Reads `tree`'s live lists again and again until the calling task is cancelled, which is what a card leaving the screen does. It makes no model call and shows each result through `show`.
    /// A card with a setting in it also reads when any setting changes; one with nothing else in it reads only then, because a setting needs no timer.
    nonisolated(nonsending) public func keepFresh(_ tree: WidgetTree, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }, show: @MainActor (WidgetTree) -> Void) async {
        guard !tree.sources.isEmpty else { return }
        let watching = tree.sources.contains { $0.kind == .setting } ? control.withLock({ $0 }) : nil
        let timed = tree.sources.contains { $0.kind != .setting }
        var current = tree, pace = RefreshPace()
        let age = tree.sources.compactMap(\.asOf).max().map { now().timeIntervalSince($0) } ?? .infinity
        do {
            if timed, age < 15 { try await sleep(.seconds(15 - age)) }
            while true {
                let edits = await watching?.settingChanges() // before the read, so a change during it is not missed
                let result = await current.filled(at: now()) { await read($0) }
                if result.tree != current { current = result.tree; await show(current) }
                guard try await Self.wait(timed ? pace.next(changed: result.changed) : nil, for: edits, sleep: sleep) else { return }
            }
        } catch { return }  // cancelled: the card left the screen
    }

    /// Returns true when `delay` has passed or `edits` yielded, whichever is first; false when neither can ever happen.
    private static func wait(_ delay: Duration?, for edits: AsyncStream<Void>?, sleep: @escaping @Sendable (Duration) async throws -> Void) async throws -> Bool {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            if let delay { group.addTask { try await sleep(delay); return true } }
            if let edits { group.addTask { await edits.first { _ in true } != nil } }
            defer { group.cancelAll() }
            while let woke = try await group.next() { if woke { return true } }
            return false
        }
    }
}
