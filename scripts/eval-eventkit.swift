// Calendar and reminders fixture for the benchmark. It touches only a calendar and a reminder list named "Rick Eval" on the
// local (On My Mac) source, and refuses a same-named one anywhere else. It never reads or changes any other calendar or list.
// Pass --source icloud on any command to use the iCloud source instead, for a Mac with no On My Mac source; the same refusal applies.
// Usage: eval-eventkit reset | teardown | event --title T --start ISO --end ISO
//        | reminder --title T | count-event --title T [--start ISO] [--attendee A] | count-reminder --title T [--completed true|false]
//        (each also takes [--source local|icloud])
import EventKit
import Foundation

let name = "Rick Eval"
nonisolated(unsafe) let store = EKEventStore()

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

var options: [String: String] = [:]
let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { fail("usage: eval-eventkit <command> [--key value]...", 2) }
var rest = arguments.dropFirst()
while let key = rest.popFirst() {
    guard key.hasPrefix("--"), let value = rest.popFirst() else { fail("bad argument: \(key)", 2) }
    options[String(key.dropFirst(2))] = value
}

func option(_ key: String) -> String {
    guard let value = options[key] else { fail("missing --\(key)", 2) }
    return value
}

func date(_ key: String) -> Date {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    guard let value = format.date(from: option(key)) else { fail("--\(key) must look like 2026-12-01T09:00:00", 2) }
    return value
}

guard try await store.requestFullAccessToEvents(), try await store.requestFullAccessToReminders() else {
    fail("Calendar or Reminders access is not granted to the app that runs this command. Allow it in System Settings > Privacy & Security.", 3)
}

let sourceName = options["source", default: "local"]
guard ["local", "icloud"].contains(sourceName) else { fail("--source must be local or icloud", 2) }
let sourceLabel = sourceName == "icloud" ? "iCloud" : "On My Mac"

func isHome(_ source: EKSource) -> Bool {
    sourceName == "icloud" ? source.sourceType == .calDAV && source.title == "iCloud" : source.sourceType == .local
}

func all(_ type: EKEntityType) -> [EKCalendar] {
    let found = store.calendars(for: type).filter { $0.title == name }
    if found.contains(where: { !isHome($0.source) }) { fail("a \"\(name)\" \(type == .event ? "calendar" : "list") exists outside \(sourceLabel); refusing to touch it") }
    return found
}

func existing(_ type: EKEntityType) -> EKCalendar? { all(type).first }

func fixture(_ type: EKEntityType) -> EKCalendar {
    guard let calendar = existing(type) else { fail("no \"\(name)\" \(type == .event ? "calendar" : "list"); run reset first") }
    return calendar
}

func create(_ type: EKEntityType) throws {
    guard let home = store.sources.first(where: isHome) else { fail("no \(sourceLabel) source (found: \(store.sources.map(\.title).joined(separator: ", "))); refusing to create \"\(name)\" elsewhere") }
    let calendar = EKCalendar(for: type, eventStore: store)
    calendar.title = name
    calendar.source = home
    try store.saveCalendar(calendar, commit: true)
}

func teardown() throws {
    for type in [EKEntityType.event, .reminder] {
        for calendar in all(type) { try store.removeCalendar(calendar, commit: true) }
    }
}

func events(in calendar: EKCalendar) -> [EKEvent] {
    let now = Date()
    let window = store.predicateForEvents(withStart: now.addingTimeInterval(-86400 * 30), end: now.addingTimeInterval(86400 * 365), calendars: [calendar])
    return store.events(matching: window)
}

func reminders(in calendar: EKCalendar) async -> [EKReminder] {
    await withCheckedContinuation { done in
        store.fetchReminders(matching: store.predicateForReminders(in: [calendar])) { done.resume(returning: $0 ?? []) }
    }
}

switch command {
case "reset":
    try teardown()
    try create(.event)
    try create(.reminder)
case "teardown":
    try teardown()
case "event":
    let event = EKEvent(eventStore: store)
    event.calendar = fixture(.event)
    event.title = option("title")
    event.startDate = date("start")
    event.endDate = date("end")
    try store.save(event, span: .thisEvent, commit: true)
case "reminder":
    let reminder = EKReminder(eventStore: store)
    reminder.calendar = fixture(.reminder)
    reminder.title = option("title")
    try store.save(reminder, commit: true)
case "count-event":
    let start = options["start"] == nil ? nil : date("start")
    print(events(in: fixture(.event)).filter { event in
        event.title == option("title") && (start == nil || event.startDate == start)
            && (options["attendee"] == nil || (event.attendees ?? []).contains { $0.url.absoluteString.lowercased() == "mailto:" + option("attendee").lowercased() })
    }.count)
case "count-reminder":
    print(await reminders(in: fixture(.reminder)).filter { $0.title == option("title") && (options["completed"] == nil || $0.isCompleted == (option("completed") == "true")) }.count)
default:
    fail("unknown command: \(command)", 2)
}
