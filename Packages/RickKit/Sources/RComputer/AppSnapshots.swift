import CoreGraphics
import Foundation
import ImageIO
import RChat

/// One row of a `get_window_state` read. A token is `<snapshot id>:<row index>`; it dies when the window is read again.
struct SnapshotRow: Sendable, Equatable {
    let token: String
    let role: String
    let label: String
    let value: String
    let frame: CGRect?
    let enabled: Bool
    let focused: Bool
    let index: Int
    let parent: Int?
    /// The font of a text field's selection or text, when the app reports it.
    let format: String

    var snapshot: String { String(token.prefix { $0 != ":" }) }

    init(token: String, role: String, label: String, value: String = "", frame: CGRect? = nil, enabled: Bool = true, focused: Bool = false, index: Int = 0, parent: Int? = nil, format: String = "") {
        self.token = token; self.role = role; self.label = label; self.value = value; self.frame = frame
        self.enabled = enabled; self.focused = focused; self.index = index; self.parent = parent; self.format = format
    }

    init?(_ json: JSONValue) {
        guard let token = json["element_token"]?.string, Self.isToken(token) else { return nil }
        let value: String
        switch json["value"] { case .string(let text)?: value = text; case .number(let number)?: value = String(number); default: value = "" }
        self.init(token: token, role: json["role"]?.string ?? "", label: json["label"]?.string ?? json["title"]?.string ?? json["description"]?.string ?? "",
                  value: value, frame: DriverReplies.frame(json["frame"]), enabled: json["enabled"] != .bool(false), focused: json["focused"] == .bool(true),
                  index: json["element_index"]?.integer ?? 0, parent: json["parent_index"]?.integer, format: json["format"]?.string ?? "")
    }

    static func isToken(_ text: String) -> Bool {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 2 && parts[0].count == 9 && parts[0].first == "s" && parts[0].dropFirst().allSatisfy(\.isHexDigit)
            && !parts[1].isEmpty && parts[1].allSatisfy(\.isNumber)
    }

    func retokenized(_ snapshot: String) -> SnapshotRow {
        SnapshotRow(token: "\(snapshot):\(index)", role: role, label: label, value: value, frame: frame, enabled: enabled, focused: focused, index: index, parent: parent, format: format)
    }

    /// Most characters of the focused row's value a read shows; other rows are cut at 40.
    private static let focusedValueLimit = 4000

    /// `token | role | label | value | flags`, the shape the model reads. A secure or password-like row never shows its value.
    var line: String {
        let hidden = role.localizedCaseInsensitiveContains("secure") || ComputerSafety.isPasswordLike(text: label)
        let kind = role.hasPrefix("AX") ? role.dropFirst(2).lowercased() : role.lowercased()
        let flags = [enabled ? nil : "disabled", focused ? "focused" : nil, hidden ? "secure" : nil].compactMap { $0 }.joined(separator: " ")
        var parts = [token, kind, label.brief(60), hidden ? "" : value.brief(focused ? Self.focusedValueLimit : 40), flags, format]
        while parts.last?.isEmpty == true { parts.removeLast() }
        return parts.joined(separator: " | ")
    }
}

/// The `+`, `~` and `-` rows of a diff read, in the markdown shape `~ [10] AXTextArea "label" = "value" [id=x]`.
/// The driver keeps unchanged rows at their index, so their tokens carry over to the new snapshot unless it says `reindexed`.
struct RowDiff: Equatable {
    var added: [SnapshotRow] = []
    var changed: [SnapshotRow] = []
    var removed: Set<Int> = []
    var reindexed = false

    /// O(lines).
    init(text: String, snapshot: String) {
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("reindexed") { reindexed = true; continue }
            guard let marker = line.first, "+~-".contains(marker) else { continue }
            var rest = line.dropFirst().drop { $0 == " " }
            guard rest.first == "[", let close = rest.firstIndex(of: "]"), let index = Int(rest[rest.index(after: rest.startIndex)..<close]) else { continue }
            if marker == "-" { removed.insert(index); continue }
            rest = rest[rest.index(after: close)...].drop { $0 == " " }
            let role = String(rest.prefix { $0 != " " })
            rest = rest.dropFirst(role.count).drop { $0 == " " }
            func quoted() -> String {
                guard rest.first == "\"", let end = rest.dropFirst().firstIndex(of: "\"") else { return "" }
                defer { rest = rest[rest.index(after: end)...].drop { $0 == " " } }
                return String(rest[rest.index(after: rest.startIndex)..<end])
            }
            let label = quoted()
            var value = ""
            if rest.hasPrefix("= ") { rest = rest.dropFirst(2); value = quoted() }
            let row = SnapshotRow(token: "\(snapshot):\(index)", role: role, label: label, value: value, index: index)
            if marker == "+" { added.append(row) } else { changed.append(row) }
        }
    }
}

enum Rematch: Equatable {
    case unique(SnapshotRow), ambiguous(Int), none
}

/// Finds a row again after its window was read again. Only an equal role and an equal, non-empty label count; a look-alike never does. O(rows).
func rematch(old: SnapshotRow, in fresh: [SnapshotRow]) -> Rematch {
    let label = old.label.folded
    guard !label.isEmpty else { return .none }
    let hits = fresh.filter { $0.role == old.role && $0.label.folded == label }
    return hits.count == 1 ? .unique(hits[0]) : hits.isEmpty ? .none : .ambiguous(hits.count)
}

/// The parameters of a read. `since: "latest"` only diffs against a read with the same ones.
struct ReadView: Equatable, Sendable {
    var query = ""
    var rows = 60
}

struct LookSnapshot: Sendable {
    let id: String
    let window: Int
    let rows: [SnapshotRow]
    /// A diff holds only the rows that were added or changed.
    let partial: Bool

    /// The snapshot a diff read produced: this one's rows under the new id, minus removed rows, with changed rows updated and added rows appended.
    /// A changed row keeps the position it had. Nil when the driver reindexed, because indices no longer line up.
    func promoted(to id: String, by diff: RowDiff) -> LookSnapshot? {
        guard !diff.reindexed else { return nil }
        let changed = Dictionary(diff.changed.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = rows.compactMap { row -> SnapshotRow? in
            guard !diff.removed.contains(row.index) else { return nil }
            guard let new = changed[row.index] else { return row.retokenized(id) }
            return SnapshotRow(token: "\(id):\(row.index)", role: new.role, label: new.label.isEmpty ? row.label : new.label, value: new.value, frame: row.frame, enabled: row.enabled, focused: row.focused, index: row.index, parent: row.parent)
        }
        return LookSnapshot(id: id, window: window, rows: kept + diff.added, partial: partial)
    }
}

struct Capture: Sendable, Equatable {
    let id: String
    let size: CGSize
    /// What the window looked like in this screenshot, to compare with a later one.
    var signature: PixelSignature?
    /// The window's bounds when it was taken; a pixel act aimed from this is refused once they differ.
    var bounds: CGRect?
}

/// Everything remembered about one app process. Different pids never share any of it.
struct PidState: Sendable {
    let session: String
    private(set) var recent: [LookSnapshot] = []
    var current: [Int: String] = [:]
    /// The title each window had when last used, which finds it again under a new id.
    var titles: [Int: String] = [:]
    var view: [Int: ReadView] = [:]
    var capture: [Int: Capture] = [:]
    /// What the model was last shown of each window, which is what the x and y it aims with are in.
    var seen: [Int: ModelView] = [:]
    /// Snapshot to the snapshot a diff read made from it with every unchanged row at the same index.
    private(set) var successor: [String: String] = [:]

    init(session: String) { self.session = session }

    static let remembered = 3

    mutating func record(_ look: LookSnapshot) {
        recent.append(look)
        if recent.count > Self.remembered { recent.removeFirst() }
        current[look.window] = look.id
    }

    mutating func promote(_ old: String, to new: String) { successor[old] = new }

    /// A row from an older snapshot, as it is in the current one, when diff reads carried it over. O(chain).
    func renewed(_ row: SnapshotRow, window: Int) -> SnapshotRow? {
        guard let now = current[window] else { return nil }
        var id = row.snapshot
        for _ in 0..<(Self.remembered * 4) where id != now { guard let next = successor[id] else { return nil }; id = next }
        // The driver reuses an index for whatever now sits there, so only the same control carries over.
        guard id == now, let carried = find("\(id):\(row.index)")?.row, carried.role == row.role, carried.label.folded == row.label.folded else { return nil }
        return carried
    }

    func find(_ token: String) -> (look: LookSnapshot, row: SnapshotRow)? {
        for look in recent.reversed() {
            if let row = look.rows.first(where: { $0.token == token }) { return (look, row) }
        }
        return nil
    }

    func latestFull(window: Int) -> LookSnapshot? { recent.last { $0.window == window && !$0.partial } }
}

/// What one `get_window_state` call returned.
struct WindowRead: Sendable {
    let snapshot: String
    let rows: [SnapshotRow]
    let truncated: Bool
    let capture: Capture?
    let image: CGImage?
    /// `diff` or `no_change` for a diff read; any other value means the driver fell back to a full read.
    let sinceStatus: String?
    let diff: String
    /// The snapshot a diff read compared with.
    let base: String?

    var isDiff: Bool { sinceStatus == "diff" || sinceStatus == "no_change" }

    init?(_ result: JSONValue) {
        guard result["isError"] != .bool(true), let data = result["structuredContent"], let snapshot = data["snapshot_id"]?.string else { return nil }
        self.snapshot = snapshot
        rows = (data["elements"]?.array ?? []).compactMap(SnapshotRow.init)
        truncated = data["truncated"] == .bool(true)
        sinceStatus = data["since_status"]?.string
        diff = data["tree_diff"]?.string ?? ""
        base = data["since"]?.string
        var decoded: CGImage?
        if let id = data["capture_id"]?.string, let local = LocalShots.take(id) {
            decoded = local
        } else if let encoded = result["content"]?.array?.first(where: { $0["type"] == .string("image") })?["data"]?.string,
           let bytes = Data(base64Encoded: encoded), bytes.count <= WindowCapture.maxDecodedBytes, let source = CGImageSourceCreateWithData(bytes as CFData, nil),
           WindowCapture.fits(source) {
            decoded = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        image = decoded
        capture = data["capture_id"]?.string.flatMap { id in decoded.map { Capture(id: id, size: CGSize(width: $0.width, height: $0.height), signature: PixelSignature($0)) } }
    }
}
