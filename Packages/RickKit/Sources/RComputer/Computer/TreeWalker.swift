import ApplicationServices
import Foundation
import RHome

enum WalkStop: String, Sendable {
    case timeout
    case nodeBudget = "node_budget"
}

/// Node and wall-clock limits for one walk. Accessibility calls are IPC to another process, so every walk is bounded.
/// The clock starts at the first node, so the limit covers the walk and not the lookup of the app.
struct TreeBudget: Sendable {
    let maxElements: Int
    let timeoutMillis: Int
    private let now: @Sendable () -> ContinuousClock.Instant
    private var started: ContinuousClock.Instant?
    private(set) var visited = 0
    private(set) var pending = 0
    private(set) var stop: WalkStop?
    /// Nodes of the budget held for siblings not yet reached (see `SiblingShares`).
    private(set) var held = 0

    init(maxElements: Int, timeoutMillis: Int, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.maxElements = maxElements; self.timeoutMillis = timeoutMillis; self.now = now
    }

    /// False means the node must not be visited and counts as discovered but pending. A limit that ran out also sets `stop`, which ends the walk;
    /// a refusal with `stop` unset only means the rest of the budget is held for later siblings, so the walk goes on to them.
    mutating func admit() -> Bool {
        let begin = started ?? now()
        started = begin
        if stop == nil {
            if visited >= maxElements { stop = .nodeBudget }
            else if begin.duration(to: now()) >= .milliseconds(timeoutMillis) { stop = .timeout }
        }
        guard stop == nil, visited < maxElements - held else { pending += 1; return false }
        visited += 1
        return true
    }

    /// Holds nodes for `children` siblings before the first is walked, so an early deep subtree cannot take the whole budget. O(1).
    mutating func reserve(children: Int) -> SiblingShares {
        let free = max(maxElements - visited - held, 0)
        let share = SiblingShares(held: children == 0 || children > SiblingShares.maxChildren ? 0 : min(children * SiblingShares.maxPerSibling, free / 2), children: children)
        held += share.held
        return share
    }

    /// Gives back a sibling's share as the walk reaches it. O(1).
    mutating func release(_ count: Int) { held = max(held - count, 0) }

    /// Ends a walk whose queue ran dry with nodes refused for held shares: the tree is partial even though no limit tripped.
    mutating func finish() { if stop == nil, pending > 0 { stop = .nodeBudget } }

    mutating func discovered(_ count: Int) { pending += count }

    /// Whether the wall limit ran out while the node just admitted was being read. `admit` only looks between nodes and one node costs several accessibility calls, each of which
    /// can wait out the messaging timeout in a stuck app, so the walk checks again before the rest of a node's reads. The node is given back as pending.
    mutating func overran() -> Bool {
        if stop == nil, let begin = started, begin.duration(to: now()) >= .milliseconds(timeoutMillis) { stop = .timeout; visited -= 1; pending += 1 }
        return stop != nil
    }

    var elapsedMillis: Int { started.map { Int($0.duration(to: now()) / .milliseconds(1)) } ?? 0 }

    /// The line that heads a partial tree, naming why the walk stopped and how to get the rest.
    var note: String? {
        guard let stop else { return nil }
        let why = switch stop {
        case .timeout: "the \(timeoutMillis) ms timeout_ms budget ran out"
        case .nodeBudget: "the max_elements node budget ran out"
        }
        let remedy = stop == .nodeBudget ? "retry with a larger max_elements" : "retry with a larger timeout_ms (e.g. 5000)"
        return "PARTIAL TREE: \(why) after \(visited) node(s) (\(pending) discovered but not visited). Every element listed is real; elements after the cut are missing. If the element you need is absent, \(remedy) or narrow with query / max_depth."
    }
}

/// How many nodes of the budget a node's children hold before the first is walked, so a deep early child (a chat sidebar) cannot leave the children after it
/// (the composer) with nothing. Lists and tables, past `maxChildren`, keep depth-first order so their first rows still show their cells.
/// The shares add up to `held`, which is at most half of what is free, and each is returned as its sibling is reached, so an unused share is never lost to later nodes.
struct SiblingShares: Sendable, Equatable {
    static let maxChildren = 16
    static let maxPerSibling = 24
    let held: Int
    let children: Int

    func of(_ position: Int) -> Int { children == 0 ? 0 : held / children + (position < held % children ? 1 : 0) }
}

/// What a requested CGWindowID turned out to be.
enum WindowScope: Sendable, Equatable {
    /// A top-level AXWindow reported the id.
    case matched
    /// WindowServer has no such window.
    case notFound
    case ownerPidMismatch(pid: pid_t, appName: String)
    /// The window exists under this pid but no AXWindow claims it. The screenshot is still the window; the tree is not.
    case axUnresolved(windowCount: Int)

    var isMatched: Bool { self == .matched }
}

/// A top-level child of the application element, reduced to what scoping needs.
struct TopLevelCandidate: Sendable, Equatable {
    var role: String
    var subrole = ""
    var identifier = ""
    var windowID: Int?

    /// A dialog does not inherit the application's menu bar.
    var isDialogLike: Bool {
        role == "AXSheet" || ["AXDialog", "AXSystemDialog", "AXSheet"].contains(subrole) || ["open-panel", "save-panel"].contains(identifier)
    }
}

struct ScopeDecision: Sendable, Equatable {
    var scope: WindowScope
    /// Indices into the candidates. Empty unless the scope matched, so a tree of some other surface is never presented as the window's.
    var walk: [Int]
}

enum WindowScoping {
    /// O(candidates). `owner` runs only when nothing claims the id, since WindowServer is read for nothing on the happy path.
    static func decide(candidates: [TopLevelCandidate], requested: Int, owner: () -> WindowOwner) -> ScopeDecision {
        let matched = Set(candidates.indices.filter { candidates[$0].role == "AXWindow" && candidates[$0].windowID == requested })
        guard !matched.isEmpty else {
            let scope: WindowScope
            switch owner() {
            case .unknown: scope = .notFound
            case .foreign(let pid, let name): scope = .ownerPidMismatch(pid: pid, appName: name)
            case .samePid: scope = .axUnresolved(windowCount: candidates.filter { $0.role == "AXWindow" }.count)
            }
            return ScopeDecision(scope: scope, walk: [])
        }
        let dialog = matched.contains { candidates[$0].isDialogLike }
        let walk = candidates.indices.filter { index in
            (candidates[index].role != "AXWindow" || matched.contains(index)) && !(dialog && candidates[index].role == "AXMenuBar")
        }
        return ScopeDecision(scope: .matched, walk: walk)
    }
}

struct TreeOptions: Sendable {
    static let defaultMaxElements = 250
    static let defaultMaxDepth = 25
    static let defaultTimeoutMillis = 1000
    var maxElements = defaultMaxElements
    var maxDepth = defaultMaxDepth
    var timeoutMillis = defaultTimeoutMillis
    var query: String?
    /// List only the titles of the menu bar, not every menu below it.
    var collapseMenus = false
}

struct WalkedNode: Sendable {
    /// The element_index: set for controls a call can act on, nil for text a call can only read.
    let index: Int?
    let node: UINode
    let title: String
    let value: String
    let description: String
    let actions: [String]
    let help: String
    let control: ControlState?
    let depth: Int
    /// The index of the nearest addressable ancestor.
    let parentIndex: Int?
    let inWebContent: Bool
    /// Inside an AXSheet subtree, which is the sheet's own controls and not the window it covers.
    let inSheet: Bool
    let element: any ComputerElement
    /// The font of a native text field's selection or text.
    var style: TextStyle?

    var frame: CGRect? { node.frame }
    /// What a person would call this element.
    var label: String? { [title, description, value, node.identifier].first { !$0.isEmpty } }
}

struct TreeWalk: Sendable {
    var nodes: [WalkedNode] = []
    /// Rows only, cut down to the query's matches and their ancestors when there is one.
    var markdown = ""
    var note: String?
    var stop: WalkStop?
    var visited = 0
    var pending = 0
    var elapsedMillis = 0
    var timeoutMillis = TreeOptions.defaultTimeoutMillis
    var scope: WindowScope?

    var addressable: [WalkedNode] { nodes.filter { $0.index != nil } }
}

enum TreeWalker {
    private static let valueRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSlider", "AXStepper", "AXCheckBox", "AXRadioButton"]
    private static let layoutRoles: Set<String> = ["AXScrollArea", "AXGroup"]
    private static let styledRoles: Set<String> = ["AXTextArea", "AXTextField"]
    /// Every web element advertises these; listing them on each row would cost a third of a web tree's text.
    private static let unlistedActions: Set<String> = ["AXShowMenu", "AXScrollToVisible"]
    static let collapsedMenuNote = "(menus collapsed: run an item with invoke_menu path, or pass query to search menu items)"

    private struct Pending {
        let element: any ComputerElement
        let depth: Int
        let parent: Int?
        let web: Bool
        let sheet: Bool
        var share = 0
    }

    /// Depth-first in document order with an explicit stack: O(nodes read) time, O(depth + width) space, no recursion to overflow.
    /// A window-scoped walk reads the app's children and AXWindows, because AXChildren omits windows while the app is in the background.
    /// Menu bars come last, so truncation never hides window content.
    static func walk(application: any ComputerElement, window: Int?, options: TreeOptions, owner: () -> WindowOwner = { .samePid },
                     now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) -> TreeWalk {
        let span = Perf.begin(.computerAX)
        defer { Perf.end(span) }
        var budget = TreeBudget(maxElements: options.maxElements, timeoutMillis: options.timeoutMillis, now: now)
        var result = TreeWalk(timeoutMillis: options.timeoutMillis)
        var roots = application.children()
        for candidate in application.elements("AXWindows") where !roots.contains(where: { $0.isSame(as: candidate) }) { roots.append(candidate) }

        let infos = roots.map { $0.node() }
        var order = Array(roots.indices)
        if let window {
            let candidates = roots.indices.map { position in
                TopLevelCandidate(role: infos[position].role, subrole: infos[position].subrole, identifier: infos[position].identifier,
                                  windowID: infos[position].role == "AXWindow" ? roots[position].windowID : nil)
            }
            let decision = WindowScoping.decide(candidates: candidates, requested: window, owner: owner)
            result.scope = decision.scope
            order = decision.walk
        }
        order = order.filter { infos[$0].role != "AXMenuBar" } + order.filter { infos[$0].role == "AXMenuBar" }

        var nodes: [WalkedNode] = []
        var lines: [(depth: Int, text: String)] = []
        var next = 0
        var stack = order.reversed().map { Pending(element: roots[$0], depth: 0, parent: nil, web: false, sheet: false) }
        while let item = stack.popLast() {
            budget.release(item.share)
            guard item.depth <= options.maxDepth else { continue }
            guard budget.admit() else {
                guard budget.stop != nil else { continue }
                budget.discovered(stack.count)
                break
            }
            let info = item.element.node()
            guard !budget.overran() else { budget.discovered(stack.count); break }
            let role = info.role.isEmpty ? "AXUnknown" : info.role
            let web = item.web || isWebContentRole(role)
            let sheet = item.sheet || role == "AXSheet"
            func descend(depth: Int, parent: Int?) {
                let direct = item.element.children()
                // A window's sheet is its child on most apps; the rest list it only under AXSheets, and its controls would be unreadable.
                let children = role == "AXWindow" ? direct + item.element.elements("AXSheets").filter { sheet in !direct.contains { $0.isSame(as: sheet) } } : direct
                let shares = budget.reserve(children: children.count)
                stack.append(contentsOf: children.enumerated().reversed().map { Pending(element: $1, depth: depth, parent: parent, web: web, sheet: sheet, share: shares.of($0)) })
            }
            if layoutRoles.contains(role) { descend(depth: item.depth, parent: item.parent); continue }

            let actions = item.element.actions()
            let title = info.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawValue = info.value.trimmingCharacters(in: .whitespacesAndNewlines)
            // A placeholder stands in for an empty field, so the model sees what the field is for.
            let value = rawValue.isEmpty ? info.placeholder.trimmingCharacters(in: .whitespacesAndNewlines) : rawValue
            let description = info.desc.trimmingCharacters(in: .whitespacesAndNewlines)
            // Finder's inline rename field has no action but a writable value; without an index nothing could set it.
            let settable = actions.isEmpty && valueRoles.contains(role) && item.element.isSettable(kAXValueAttribute)
            let addressable = (!actions.isEmpty || settable) && info.enabled
            if !addressable, title.isEmpty, description.isEmpty, value.isEmpty, role != "AXWindow", role != "AXSheet" {
                descend(depth: item.depth + 1, parent: item.parent)
                continue
            }
            let index = addressable ? next : nil
            if addressable { next += 1 }
            var shown = info
            shown.role = role
            var walked = WalkedNode(index: index, node: shown, title: title, value: value, description: description, actions: actions,
                                    help: addressable ? item.element.help() : "", control: control(of: item.element, addressable: addressable, secure: info.isSecure),
                                    depth: item.depth, parentIndex: item.parent, inWebContent: web, inSheet: sheet, element: item.element)
            if addressable, !web, !info.isSecure, styledRoles.contains(role) { walked.style = item.element.textStyle() }
            var text = line(walked)
            if role == "AXMenuBar", options.collapseMenus { text += " " + collapsedMenuNote }
            lines.append((item.depth, text))
            nodes.append(walked)
            // A closed menu stays collapsed: its items are reachable through invoke_menu or a query, and walking them ate most of a browser read.
            if role == "AXMenuBarItem", options.collapseMenus, item.element.text(kAXSelectedAttribute) != "1" { continue }
            descend(depth: item.depth + 1, parent: index ?? item.parent)
        }

        budget.finish()
        let rendered = render(prune(lines))
        result.nodes = nodes
        result.markdown = options.query.map { filter(rendered, query: $0) } ?? rendered
        result.note = budget.note
        result.stop = budget.stop
        result.visited = budget.visited
        result.pending = budget.pending
        result.elapsedMillis = budget.elapsedMillis
        return result
    }

    /// A secure field reports no value: the control read below would otherwise hand its AXValue to the model.
    private static func control(of element: any ComputerElement, addressable: Bool, secure: Bool) -> ControlState? {
        guard addressable else { return nil }
        return secure ? ControlState() : element.controlState()
    }

    static func isWebContentRole(_ role: String) -> Bool {
        let normalized = String(role.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }).lowercased()
        return normalized.contains("webarea") || normalized.contains("documentweb") || normalized == "document"
    }

    // MARK: Rendering

    /// `- [N] AXRole "title" = "value" (description) [id=x help="..." actions=[press]]`
    static func line(_ node: WalkedNode) -> String {
        var text = node.index.map { "- [\($0)] \(node.node.role)" } ?? "- \(node.node.role)"
        if !node.title.isEmpty { text += " \"\(node.title)\"" }
        if !node.value.isEmpty { text += " = \"\(node.value)\"" }
        // A description that only repeats the title is not shown twice.
        if !node.description.isEmpty, node.description != node.title { text += " (\(node.description))" }
        guard node.index != nil else { return text }
        var attributes: [String] = []
        if !node.node.identifier.trimmingCharacters(in: .whitespaces).isEmpty { attributes.append("id=\(node.node.identifier)") }
        if !node.help.isEmpty { attributes.append("help=\"\(node.help)\"") }
        if let style = node.style { attributes.append("format=\"\(style.summary)\"") }
        let shown = node.actions.filter { !unlistedActions.contains($0) }.map { ($0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0).lowercased() }
        if !shown.isEmpty { attributes.append("actions=[\(shown.joined(separator: ","))]") }
        return attributes.isEmpty ? text : text + " [" + attributes.joined(separator: " ") + "]"
    }

    static func render(_ lines: [(depth: Int, text: String)]) -> String {
        lines.map { String(repeating: "  ", count: $0.depth) + $0.text + "\n" }.joined()
    }

    /// Drops a static-text leaf that only repeats text its parent row already shows (a web button "Save case" holding a child "Save case").
    /// The rows keep their indices and a query for the text still matches the parent. O(rows): the parent is the nearest earlier row
    /// one level up, which `lastAtDepth` tracks.
    static func prune(_ lines: [(depth: Int, text: String)]) -> [(depth: Int, text: String)] {
        var keep = [Bool](repeating: true, count: lines.count)
        var lastAtDepth: [Int: Int] = [:]
        for position in lines.indices {
            let (depth, text) = lines[position]
            defer { lastAtDepth[depth] = position }
            guard depth > 0, let echo = echoText(text), position + 1 == lines.count || lines[position + 1].depth <= depth,
                  let parent = lastAtDepth[depth - 1], quotedText(lines[parent].text, contains: echo) else { continue }
            keep[position] = false
        }
        return lines.indices.filter { keep[$0] }.map { lines[$0] }
    }

    /// The text of a bare static-text row, `- [N] AXStaticText = "text"` with nothing else on it.
    private static func echoText(_ line: String) -> String? {
        guard line.hasPrefix("- ") else { return nil }
        var rest = Substring(line.dropFirst(2))
        if rest.hasPrefix("[") {
            guard let close = rest.range(of: "] ") else { return nil }
            rest = rest[close.upperBound...]
        }
        let opening = "AXStaticText = \""
        guard rest.hasPrefix(opening), rest.hasSuffix("\"") else { return nil }
        let text = rest.dropFirst(opening.count).dropLast()
        return !text.isEmpty && !text.contains("\"") ? String(text) : nil
    }

    private static func quotedText(_ line: String, contains text: String) -> Bool {
        line.split(separator: "\"", omittingEmptySubsequences: false).enumerated().contains { $0.offset % 2 == 1 && $0.element.contains(text) }
    }

    /// The rows containing `query`, or any of its `|` separated alternatives, case-insensitively, each with its ancestor chain. Indices are not renumbered.
    static func filter(_ markdown: String, query: String) -> String {
        let needles = query.lowercased().split(separator: "|").map(String.init)
        var ancestor: [String] = [], emitted: [String?] = [], out: [String] = []
        for part in markdown.split(separator: "\n") {
            let line = String(part)
            let depth = line.prefix { $0 == " " }.count / 2
            while ancestor.count <= depth { ancestor.append(""); emitted.append(nil) }
            for level in (depth + 1)..<emitted.count { emitted[level] = nil }
            ancestor[depth] = line
            let lowered = line.lowercased()
            guard needles.isEmpty || needles.contains(where: { lowered.contains($0) }) else { continue }
            for level in 0..<depth where !ancestor[level].isEmpty && emitted[level] != ancestor[level] {
                emitted[level] = ancestor[level]
                out.append(ancestor[level])
            }
            emitted[depth] = line
            out.append(line)
        }
        return out.isEmpty ? "" : out.joined(separator: "\n") + "\n"
    }

    /// The indices of the rows in a rendered tree.
    static func indices(in markdown: String) -> Set<Int> {
        Set(MarkdownRow.parse(markdown).compactMap(\.index))
    }
}
