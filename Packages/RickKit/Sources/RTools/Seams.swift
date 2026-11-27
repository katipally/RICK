import Foundation

/// Thin boundaries to the system. Tool logic only talks to these, so tests swap in fakes.

public struct ProcessSpec: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    public var directory: URL?
    /// The child's whole environment; nil inherits this process's.
    public var environment: [String: String]?
    public var timeout: Duration
    /// Output beyond this many bytes is dropped (and counted), never buffered.
    public var maxBytes: Int
    /// With a value, the result also carries the last this many bytes of output, kept in a rolling window, so what a failing command printed last survives `maxBytes`.
    public var tailBytes: Int
    /// At the timeout the group gets SIGTERM, and SIGKILL this much later if it is still running. Zero kills at once.
    public var grace: Duration
    public init(_ executable: String, _ arguments: [String] = [], directory: URL? = nil, environment: [String: String]? = nil, timeout: Duration = .seconds(30), maxBytes: Int = 64 * 1024, tailBytes: Int = 0, grace: Duration = .zero) {
        self.executable = executable; self.arguments = arguments; self.directory = directory; self.environment = environment; self.timeout = timeout; self.maxBytes = maxBytes; self.tailBytes = tailBytes; self.grace = grace
    }
}

public struct ProcessResult: Sendable, Equatable {
    public var status: Int32
    public var output: String
    public var droppedBytes: Int
    public var timedOut: Bool
    /// The end of the output when the spec asked for `tailBytes`, else empty.
    public var tail: String
    public init(status: Int32 = 0, output: String = "", droppedBytes: Int = 0, timedOut: Bool = false, tail: String = "") {
        self.status = status; self.output = output; self.droppedBytes = droppedBytes; self.timedOut = timedOut; self.tail = tail
    }
}

/// Runs a child in its own process group. Cancelling the caller or hitting the timeout (after `grace`) kills the whole group.
public protocol ProcessRunning: Sendable {
    func run(_ spec: ProcessSpec) async throws -> ProcessResult
}

public struct FetchedPage: Sendable, Equatable {
    public var status: Int
    public var contentType: String
    public var data: Data
    public var truncated: Bool
    /// The wait a 429 or 503 asked for in its Retry-After header.
    public var retryAfter: Duration?
    public init(status: Int = 200, contentType: String = "text/html", data: Data, truncated: Bool = false, retryAfter: Duration? = nil) {
        self.status = status; self.contentType = contentType; self.data = data; self.truncated = truncated; self.retryAfter = retryAfter
    }
}

/// A failure worth retrying: a timeout or a dropped connection, not a refusal.
public struct TransientFetchError: Error, LocalizedError, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// A host that could not be reached or trusted (DNS, TLS, anything else the network refused). Another host may still answer,
/// unlike being offline or refused by the address guard, which stay `ChatError`.
public struct HostUnreachableError: Error, LocalizedError, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public protocol Fetching: Sendable {
    func fetch(_ request: URLRequest, maxBytes: Int) async throws -> FetchedPage
}

extension Fetching {
    public func fetch(_ url: URL, maxBytes: Int) async throws -> FetchedPage { try await fetch(URLRequest(url: url), maxBytes: maxBytes) }
}

public protocol Pasteboarding: Sendable {
    func read() -> String?
    func write(_ text: String)
}

public struct AppInfo: Sendable, Equatable {
    public var name: String
    public var bundleID: String
    public var pid: Int32
    public init(name: String, bundleID: String, pid: Int32) { self.name = name; self.bundleID = bundleID; self.pid = pid }
}

public protocol Workspacing: Sendable {
    func runningApps() -> [AppInfo]
    /// Launches or activates the app with this name or bundle id. Returns its display name.
    func launch(_ nameOrBundleID: String) async throws -> String
    /// The bundle id of the app that `launch` would start for this name or bundle id, or nil when there is none.
    func bundleID(of nameOrBundleID: String) -> String?
    func terminate(pid: Int32) -> Bool
    /// Opens a URL or file in its default app.
    func open(_ url: URL) async throws
    /// Moves items to the Trash and returns where each one went. Never deletes.
    func trash(_ urls: [URL]) async throws -> [URL: URL]
    func reveal(_ url: URL)
}

extension Workspacing {
    public func bundleID(of nameOrBundleID: String) -> String? { nil }
}

public protocol Notifying: Sendable {
    func post(title: String, body: String) async throws
}

public struct EventItem: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var location: String
    public var notes: String
    public var calendar: String
    /// Display names of the other people invited. Nil when the store does not say, as in an event made here.
    public var attendees: [String]?
    /// Whether the event blocks the person's time: not marked free, declined or cancelled. Nil when the store does not say.
    public var busy: Bool?
    public init(id: String, title: String, start: Date, end: Date, allDay: Bool = false, location: String = "", notes: String = "", calendar: String = "", attendees: [String]? = nil, busy: Bool? = nil) {
        self.id = id; self.title = title; self.start = start; self.end = end; self.allDay = allDay
        self.location = location; self.notes = notes; self.calendar = calendar; self.attendees = attendees; self.busy = busy
    }
}

/// Fields to set on create (title and start required) or change on update (nil keeps the current value).
public struct EventChange: Sendable, Equatable {
    public var title: String?, start: Date?, end: Date?, allDay: Bool?, location: String?, notes: String?, calendar: String?
    public init(title: String? = nil, start: Date? = nil, end: Date? = nil, allDay: Bool? = nil, location: String? = nil, notes: String? = nil, calendar: String? = nil) {
        self.title = title; self.start = start; self.end = end; self.allDay = allDay
        self.location = location; self.notes = notes; self.calendar = calendar
    }
}

public struct ReminderItem: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var due: Date?
    public var dueHasTime: Bool
    public var done: Bool
    public var notes: String
    public var list: String
    public var repeats: ReminderRepeat?
    public init(id: String, title: String, due: Date? = nil, dueHasTime: Bool = false, done: Bool = false, notes: String = "", list: String = "", repeats: ReminderRepeat? = nil) {
        self.id = id; self.title = title; self.due = due; self.dueHasTime = dueHasTime; self.done = done; self.notes = notes; self.list = list; self.repeats = repeats
    }
}

public struct ReminderChange: Sendable, Equatable {
    public var title: String?, due: Date?, dueHasTime: Bool?, done: Bool?, notes: String?, list: String?, repeats: ReminderRepeat?
    public init(title: String? = nil, due: Date? = nil, dueHasTime: Bool? = nil, done: Bool? = nil, notes: String? = nil, list: String? = nil, repeats: ReminderRepeat? = nil) {
        self.title = title; self.due = due; self.dueHasTime = dueHasTime; self.done = done; self.notes = notes; self.list = list; self.repeats = repeats
    }
}

/// The events of a range in start order, cut at a store's cap; `more` counts what the cap left out.
public struct EventPage: Sendable, Equatable {
    public var items: [EventItem]
    public var more: Int
    public init(items: [EventItem], more: Int = 0) { self.items = items; self.more = more }
}

public protocol EventStoring: Sendable {
    func events(from: Date, to: Date) async throws -> [EventItem]
    func eventPage(from: Date, to: Date) async throws -> EventPage
    func addEvent(_ change: EventChange) async throws -> EventItem
    func editEvent(id: String, _ change: EventChange) async throws -> EventItem
    func event(id: String) async throws -> EventItem
    func removeEvent(id: String) async throws
    /// Open reminders, plus completed ones when `includeDone`.
    func reminders(includeDone: Bool) async throws -> [ReminderItem]
    func addReminder(_ change: ReminderChange) async throws -> ReminderItem
    func editReminder(id: String, _ change: ReminderChange) async throws -> ReminderItem
    func reminder(id: String) async throws -> ReminderItem
    func removeReminder(id: String) async throws
}

public struct ContactItem: Sendable, Equatable {
    public var name: String
    public var organization: String
    public var phones: [String]
    public var emails: [String]
    public init(name: String, organization: String = "", phones: [String] = [], emails: [String] = []) {
        self.name = name; self.organization = organization; self.phones = phones; self.emails = emails
    }
}

/// An email address of the person's own, with where the system had it.
public struct OwnAddress: Sendable, Equatable {
    public var address: String
    public var source: String
    public init(_ address: String, source: String) { self.address = address; self.source = source }
}

public protocol ContactSearching: Sendable {
    func search(_ query: String, limit: Int) async throws -> [ContactItem]
    /// The person's own card, nil when none is set. Throws when Contacts is not allowed.
    func me() async throws -> ContactItem?
    /// The person's own emails from system account settings (Apple ID, configured mail accounts), never from mail, web or screen content. Empty when none can be read.
    func accountAddresses() async -> [OwnAddress]
}

public extension ContactSearching {
    func me() async throws -> ContactItem? { nil }
    func accountAddresses() async -> [OwnAddress] { [] }
}

public enum SystemKey: Sendable, Equatable { case brightnessUp, brightnessDown, playPause, next, previous, lock }

/// The Mac's output volume and the system keys. Needs no process, so tests replace it.
public protocol SystemControlling: Sendable {
    /// The default output device's volume, 0 to 100. Nil when there is no device or it has no volume control.
    func volume() -> Int?
    func setVolume(_ percent: Int) -> Bool
    func muted() -> Bool?
    func setMuted(_ on: Bool) -> Bool
    /// Presses a system key `times` times. Throws when Rick may not post key events.
    func press(_ key: SystemKey, times: Int) throws
}

public extension EventStoring {
    func eventPage(from: Date, to: Date) async throws -> EventPage { EventPage(items: try await events(from: from, to: to)) }
}
