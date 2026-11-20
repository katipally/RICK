import CoreGraphics
import Foundation
import os
import RChat

/// `s<8 hex digits>:<row>`: the snapshot a row was read in, and its place in it.
enum ElementToken {
    private static let counter = OSAllocatedUnfairLock(initialState: UInt32(0))

    /// Ids are unique for the process, not per session, so a token from one session never resolves in another by accident.
    static func mint() -> UInt32 { counter.withLock { $0 &+= 1; return $0 } }

    static func label(_ snapshot: UInt32) -> String { "s" + String(format: "%08x", snapshot) }

    static func format(snapshot: UInt32, row: Int) -> String { "\(label(snapshot)):\(row)" }

    static func parse(_ token: String) -> (snapshot: UInt32, row: Int)? {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let snapshot = snapshot(fromLabel: String(parts[0])),
              !parts[1].isEmpty, parts[1].allSatisfy({ $0.isASCII && $0.isNumber }), let row = Int(parts[1]) else { return nil }
        return (snapshot, row)
    }

    /// The snapshot id in `s0000002a`.
    static func snapshot(fromLabel label: String) -> UInt32? {
        guard label.count == 9, label.first == "s", label.dropFirst().allSatisfy(\.isHexDigit) else { return nil }
        return UInt32(label.dropFirst(), radix: 16)
    }
}

/// The addressable elements of one window read, by row. A token names a row of one snapshot.
struct ElementSnapshot: Sendable {
    let id: UInt32
    let pid: pid_t
    let windowID: Int
    let elements: [any ComputerElement]
    /// Screen points, by row.
    let frames: [CGRect?]
}

/// A screenshot a pixel call may aim at: its size in pixels against the window's bounds in screen points.
struct ComputerCapture: Sendable, Equatable {
    let id: String
    let pid: pid_t
    let windowID: Int
    let bounds: CGRect
    let pixelSize: CGSize
}

/// A diff is only meaningful between two reads made with the same query and limits.
struct ViewKey: Hashable, Sendable {
    var query: String?
    var maxElements: Int
    var maxDepth: Int?
}

/// The rows of an earlier read, kept so a later read of the same view can say what changed.
struct ReadMemory: Sendable {
    let id: UInt32
    let pid: pid_t
    let windowID: Int
    let key: ViewKey
    let rows: [MarkdownRow]
    let at: ContinuousClock.Instant
}

struct ResolvedElement: Sendable {
    let snapshot: ElementSnapshot
    let row: Int
    /// The frame read again after the element was scrolled into view, which the snapshot's no longer describes.
    var live: CGRect?
    var element: any ComputerElement { snapshot.elements[row] }
    var frame: CGRect? { live ?? snapshot.frames[row] }
    var token: String { ElementToken.format(snapshot: snapshot.id, row: row) }
}

enum TokenResolution: Sendable {
    case element(ResolvedElement)
    case refused(JSONValue)
}

struct ComputerSession: Sendable {
    var lanes: [pid_t: [ElementSnapshot]] = [:]
    var reads: [ReadMemory] = []
    var captures: [ComputerCapture] = []
}

/// Per-label state: element snapshots, the reads a diff compares with, and screenshots. All of it is bounded, and `end` drops a label's share.
/// Lookups scan at most `sessionLimit * snapshotsPerPid` snapshots and `readsTotal` reads.
struct ComputerSessionStore: Sendable {
    static let sessionLimit = 64
    /// Snapshots kept per process; a newer read of the same window replaces its older one, so a token dies when its window is read again.
    static let snapshotsPerPid = 8
    static let readsPerWindow = 8
    static let readsTotal = 32
    static let capturesPerSession = 16
    static let readLifetime = Duration.seconds(15 * 60)

    private var sessions: [String: ComputerSession] = [:]
    /// Least recently used first.
    private var recency: [String] = []

    var labels: [String] { recency }

    private mutating func touch(_ label: String) {
        recency.removeAll { $0 == label }
        recency.append(label)
        if recency.count > Self.sessionLimit { sessions[recency.removeFirst()] = nil }
    }

    /// Returns the ids of the snapshots this one replaced or pushed out; their tokens are stale from now on.
    mutating func publish(_ snapshot: ElementSnapshot, session label: String) -> [UInt32] {
        touch(label)
        var lane = sessions[label, default: ComputerSession()].lanes[snapshot.pid] ?? []
        var retired = lane.filter { $0.windowID == snapshot.windowID }.map(\.id)
        lane.removeAll { $0.windowID == snapshot.windowID }
        lane.append(snapshot)
        while lane.count > Self.snapshotsPerPid { retired.append(lane.removeFirst().id) }
        sessions[label, default: ComputerSession()].lanes[snapshot.pid] = lane
        return retired
    }

    func current(pid: pid_t, session label: String) -> [ElementSnapshot] { sessions[label]?.lanes[pid] ?? [] }

    func resolve(token: String, session label: String, pid: pid_t? = nil, window: Int? = nil) -> TokenResolution {
        guard let (id, row) = ElementToken.parse(token) else {
            let example = pid.flatMap { current(pid: $0, session: label).last }.map { ElementToken.format(snapshot: $0.id, row: 11) } ?? "s0000002a:11"
            return .refused(ComputerReply.refusal("invalid_element_token", "element_token \"\(token)\" has invalid format: use <snapshot_id>:<row>, e.g. \"\(example)\".", next: "get_window_state"))
        }
        guard let snapshot = find(id, preferring: label) else {
            let known = pid.map { current(pid: $0, session: label) } ?? []
            let phrase = known.isEmpty ? "" : "; current snapshots for pid \(pid ?? 0): " + known.map { "\(ElementToken.label($0.id)) (window \($0.windowID))" }.joined(separator: ", ")
            let message = "element_token is stale; call get_window_state again to refresh" + phrase
            let currents = known.map { JSONValue.object(["snapshot_id": .string(ElementToken.label($0.id)), "window_id": .int($0.windowID)]) }
            return .refused(ComputerReply.refusal("stale_element", message, next: "get_window_state", ["current_snapshots": .array(currents)]))
        }
        if let window, window != snapshot.windowID {
            return .refused(ComputerReply.refusal("conflicting_element_target", "element_token conflicts with window_id", next: "get_window_state"))
        }
        guard snapshot.elements.indices.contains(row) else {
            let rows = snapshot.elements.isEmpty ? "no rows" : "rows [0] to [\(snapshot.elements.count - 1)] only"
            return .refused(ComputerReply.refusal("invalid_element_token", "element_token \(token) is out of range: snapshot \(ElementToken.label(id)) has \(rows). Re-read with a larger max_elements, or a query that matches the target.", next: "get_window_state"))
        }
        return .element(ResolvedElement(snapshot: snapshot, row: row))
    }

    private func find(_ id: UInt32, preferring label: String) -> ElementSnapshot? {
        func search(_ session: ComputerSession?) -> ElementSnapshot? {
            session?.lanes.values.lazy.compactMap { lane in lane.first { $0.id == id } }.first
        }
        if let hit = search(sessions[label]) { return hit }
        for other in recency.reversed() where other != label { if let hit = search(sessions[other]) { return hit } }
        return nil
    }

    // MARK: Reads for diffs

    mutating func remember(_ read: ReadMemory, session label: String) {
        touch(label)
        var memory = sessions[label, default: ComputerSession()].reads.filter { $0.id != read.id && read.at - $0.at <= Self.readLifetime }
        memory.append(read)
        while memory.filter({ $0.pid == read.pid && $0.windowID == read.windowID }).count > Self.readsPerWindow {
            if let oldest = memory.firstIndex(where: { $0.pid == read.pid && $0.windowID == read.windowID }) { memory.remove(at: oldest) }
        }
        if memory.count > Self.readsTotal { memory.removeFirst(memory.count - Self.readsTotal) }
        sessions[label, default: ComputerSession()].reads = memory
    }

    func read(_ id: UInt32, session label: String, now: ContinuousClock.Instant = .now) -> ReadMemory? {
        sessions[label]?.reads.first { $0.id == id && now - $0.at <= Self.readLifetime }
    }

    /// The newest read of this window with the same view, other than `id`, for `since: "latest"`.
    func latestRead(pid: pid_t, window: Int, key: ViewKey, excluding id: UInt32?, session label: String, now: ContinuousClock.Instant = .now) -> ReadMemory? {
        sessions[label]?.reads.last { $0.pid == pid && $0.windowID == window && $0.key == key && $0.id != id && now - $0.at <= Self.readLifetime }
    }

    // MARK: Screenshots

    mutating func record(_ capture: ComputerCapture, session label: String) {
        touch(label)
        var captures = sessions[label, default: ComputerSession()].captures
        captures.append(capture)
        if captures.count > Self.capturesPerSession { captures.removeFirst() }
        sessions[label, default: ComputerSession()].captures = captures
    }

    func capture(_ id: String, session label: String) -> ComputerCapture? { sessions[label]?.captures.first { $0.id == id } }

    /// The newest screenshot of a window, whose pixel frame a pixel call without a `capture_id` may use.
    func latestCapture(pid: pid_t, window: Int, session label: String) -> ComputerCapture? {
        sessions[label]?.captures.last { $0.pid == pid && $0.windowID == window }
    }

    @discardableResult
    mutating func end(_ label: String) -> Bool {
        recency.removeAll { $0 == label }
        return sessions.removeValue(forKey: label) != nil
    }
}
