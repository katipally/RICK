import Foundation
import RCore
import RHome

/// Which task each phone send started, so a phone that retries after a lost answer, or after reconnecting from its outbox, gets the task it already started and never a second one.
/// Keeps the newest `limit` keys, across restarts of the Mac app. Lookup and insert are O(1) apart from the write, which is O(limit).
actor RunKeys {
    static let limit = 256

    private var started: [String: TaskID]
    /// Oldest first, so the oldest key is the one forgotten.
    private var order: [String]
    private var inFlight: [String: Task<TaskRecord, Error>] = [:]
    private let url: URL

    init(directory: URL) {
        url = directory.appendingPathComponent("runs.json")
        let saved = (try? JSONDecoder().decode([[String]].self, from: Data(contentsOf: url))) ?? []
        order = saved.map { $0[0] }
        started = Dictionary(saved.map { ($0[0], $0[1]) }) { $1 }
    }

    /// Runs `start` once per key. A second call while the first is running waits for the same task; a call after it returns the task by `lookup`.
    func run(key: String, goal: String, origin: String, lookup: @Sendable (TaskID) async -> TaskRecord?, start: @escaping @Sendable () async throws -> TaskRecord) async throws -> TaskRecord {
        if let known = started[key] { return await lookup(known) ?? TaskRecord(id: known, origin: origin, goal: goal, status: .completed) }
        if let running = inFlight[key] { return try await running.value }
        let task = Task { try await start() }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        let record = try await task.value
        started[key] = record.id
        order.append(key)
        if order.count > Self.limit { started[order.removeFirst()] = nil }
        save()
        return record
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(order.compactMap { key in started[key].map { [key, $0] } }) else { return }
        do { try data.write(to: url, options: .atomic); chmod(url.path, 0o600) } catch { RickLog.error("Could not save the phone's send keys: \(error.localizedDescription)") }
    }
}
