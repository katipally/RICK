import Foundation
import RHome

/// Where a list gets its items: a closed set the Mac reads itself, never a URL, a script or a tool call.
public struct WidgetSource: Codable, Sendable, Equatable {
    /// `setting` is Rick's own: it keeps a toggle, a stepper or a pick showing the setting's current value. A model's card never carries one.
    public enum Kind: String, Codable, Sendable, CaseIterable { case calendar, reminders, files, task, setting }

    public var kind: Kind
    /// files: the folder. task: a task id, or none for the task that showed the card. setting: the key.
    public var target: String?
    /// At most `WidgetLimits.sourceItems`.
    public var limit: Int?
    /// Set by Rick, never by the model: when the items were read, and how many more the source had than are shown.
    public var asOf: Date?
    public var more: Int?

    public init(_ kind: Kind, target: String? = nil, limit: Int? = nil) { self.kind = kind; self.target = target; self.limit = limit }

    var isValid: Bool {
        (limit.map { (1...WidgetLimits.sourceItems).contains($0) } ?? true)
            && (target?.utf8.count ?? 0) <= WidgetLimits.sourceTarget && ((kind != .files && kind != .setting) || !(target?.isEmpty ?? true))
    }
}

/// What a source held when it was read. `total` counts what it had in all, so a clipped list can say how many more.
/// A setting has no items: `value` is what its toggle, stepper or pick shows.
public struct SourceReading: Sendable, Equatable {
    public var items: [WidgetNode.Item]
    public var total: Int
    public var value: Double?
    public init(items: [WidgetNode.Item], total: Int, value: Double? = nil) { self.items = items; self.total = total; self.value = value }
}

extension WidgetNode {
    /// Rebuilds this part and its children, handing each live list to `change` in reading order. O(n).
    public func rebuilt(_ change: (inout WidgetNode) -> Void) -> WidgetNode {
        var node = self
        if source != nil { change(&node) }
        node.children = children?.map { $0.rebuilt(change) }
        return node
    }

    /// Rebuilds this part and its children, handing every part to `change`, parents first. O(n).
    public func mapped(_ change: (inout WidgetNode) -> Void) -> WidgetNode {
        var node = self
        change(&node)
        node.children = node.children?.map { $0.mapped(change) }
        return node
    }

    /// A live list as a model wrote it: whatever items or read time it claimed are dropped, so only a read by Rick can set them.
    mutating func unread() { items = []; source?.asOf = nil; source?.more = nil }

    /// What a live list says besides its items.
    public var liveNotes: [String] {
        guard let source else { return [] }
        guard let asOf = source.asOf else { return ["Not available"] }
        var notes: [String] = items?.isEmpty ?? true ? ["Nothing to show"] : []
        if let more = source.more, more > 0 { notes.append("and \(more) more") }
        return notes + ["As of " + asOf.formatted(date: .abbreviated, time: .shortened)]
    }
}

extension WidgetTree {
    /// The live lists, in reading order.
    public var sources: [WidgetSource] { nodes.compactMap(\.source) }

    /// Every live list, and every setting-bound control, read again through `read`. One that cannot be read keeps what it had, so a card that cannot refresh still shows its last snapshot with its time.
    /// Items are clipped, with the rest counted in `more`, until the whole card fits every limit again. Reads once, rebuilds at most six times: O(n) each.
    nonisolated(nonsending) public func filled(at now: Date, _ read: (WidgetSource) async -> SourceReading?) async -> (tree: WidgetTree, changed: Bool) {
        var readings: [SourceReading?] = []
        for source in sources { readings.append(await read(source)) }
        guard readings.contains(where: { $0 != nil }) else { return (self, false) }
        for cap in [WidgetLimits.sourceItems, 10, 5, 2, 1, 0] {
            var index = 0
            let root = root.rebuilt { node in
                defer { index += 1 }
                guard let reading = readings[index] else { return }
                if node.source?.kind == .setting {
                    node.value = reading.value ?? node.value
                    node.source?.asOf = now
                    return
                }
                let shown = reading.items.prefix(min(cap, node.source?.limit ?? cap)).map { WidgetNode.Item(title: WidgetNode.redact($0.title), detail: $0.detail.map(WidgetNode.redact)) }
                node.items = shown
                node.source?.asOf = now
                node.source?.more = max(reading.total - shown.count, 0)
            }
            if let tree = try? WidgetTree(root: root) { return (tree, tree.nodes.map(\.items) != nodes.map(\.items) || tree.nodes.map(\.value) != nodes.map(\.value)) }
        }
        return (self, false)
    }
}
