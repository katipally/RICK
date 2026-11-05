import CoreGraphics
import Foundation
import RChat

/// One page element a model can name: what it is, what it is called and what can be done to it.
struct SemanticNode: Equatable, Sendable {
    var role: String
    var name: String
    var value: String?
    var states: [String: JSONValue]
    var actions: [String]
    var frame: String
    var visibility: String
    var backendNodeID: Int

    var json: JSONValue {
        .object(["role": .string(role), "name": .string(name), "value": value.map(JSONValue.string) ?? .null, "states": .object(states),
                 "actions": .array(actions.map(JSONValue.string)), "frame": .string(frame), "visibility": .string(visibility)])
    }
}

struct SemanticPage: Equatable, Sendable {
    /// Selected nodes in snapshot order; a ref is `p<snapshot>:<position>`.
    var selected: [SemanticNode]
    var outline: String
    var complete: Bool
    var totalNodes: Int
    var omittedHidden: Int
    var omittedNoLayout: Int
    var omittedBudget: Int
    var scope: String
}

/// Turns the browser's DOM snapshot and accessibility tree into the semantic page a model reads, in the shape of the helper's `semantic_v2`.
/// The accessibility tree names and orders the elements; the DOM snapshot says where each one is and whether it is hidden.
enum SemanticSnapshotBuilder {
    /// Elements in one snapshot. A page with more is returned incomplete, because a partial tree cannot prove that something is absent.
    static let nodeBudget = 400
    static let nameLimit = 200
    static let valueLimit = 200
    static let outlineLines = 40
    static let outlineLineLimit = 100
    /// A node this far outside the viewport still ranks above ones that are not near it.
    static let nearViewportMargin: CGFloat = 600
    static let computedStyles = ["display", "visibility", "opacity", "cursor", "pointer-events"]

    private static let clickRoles: Set<String> = ["button", "link", "checkbox", "radio", "switch", "tab", "menuitem", "menuitemcheckbox", "menuitemradio",
                                                   "option", "treeitem", "slider", "spinbutton", "combobox", "listbox", "summary", "disclosuretriangle", "popupbutton"]
    private static let typeRoles: Set<String> = ["textbox", "searchbox", "textfield"]
    private static let contentRoles: Set<String> = ["heading", "paragraph", "image", "img", "cell", "gridcell", "columnheader", "rowheader", "listitem", "alert", "status"]
    /// A text node adds nothing when its parent already carries the same words.
    private static let textHostRoles: Set<String> = ["generic", "paragraph", "listitem", "cell", "gridcell", "section", "article", "main", "group", "div", "labeltext"]
    private static let states = ["checked", "disabled", "editable", "expanded", "focused", "focusable", "pressed", "required", "selected"]

    struct DOMMeta {
        var tag = ""
        var attributes: [String: String] = [:]
        var clickable = false
        var bounds: CGRect?
        var styles: [String: String] = [:]
        var document = 0
    }

    /// O(nodes) over the DOM snapshot and the accessibility tree.
    static func build(ax: JSONValue, snapshot: JSONValue, viewport: CGRect?, query: String?) -> SemanticPage {
        let meta = index(snapshot)
        let nodes = ax["nodes"]?.array ?? []
        let byID = Dictionary(nodes.compactMap { node in node["nodeId"]?.string.map { ($0, node) } }, uniquingKeysWith: { first, _ in first })
        let mainFrame = nodes.first?["frameId"]?.string
        var candidates: [(node: SemanticNode, rank: Int)] = []
        var hidden = 0, noLayout = 0
        for node in nodes where node["ignored"] != .bool(true) {
            guard let backend = node["backendDOMNodeId"]?.integer else { continue }
            let role = text(node["role"]).lowercased()
            let dom = meta[backend]
            let parentRole = node["parentId"]?.string.flatMap { byID[$0] }.map { text($0["role"]).lowercased() }
            var semantic = SemanticNode(role: role, name: clip(text(node["name"]), nameLimit), value: nil, states: stateMap(node, dom: dom), actions: [],
                                        frame: node["frameId"]?.string == mainFrame || mainFrame == nil ? "main" : "iframe", visibility: "unknown", backendNodeID: backend)
            let visibility = classify(dom, viewport: viewport)
            guard visibility != "css_hidden" else { hidden += 1; continue }
            guard visibility != "no_layout" else { noLayout += 1; continue }
            semantic.visibility = visibility
            semantic.actions = actions(role: role, dom: dom, states: semantic.states)
            let isProtected = semantic.states["protected"] == .bool(true)
            if !isProtected, let value = scalar(node["value"]), !value.isEmpty { semantic.value = clip(value, valueLimit) }
            guard !semantic.actions.isEmpty || isContent(role: role, name: semantic.name, parentRole: parentRole) else { continue }
            candidates.append((semantic, rank(visibility)))
        }
        let needle = (query ?? "").lowercased()
        let matching = needle.isEmpty ? candidates : candidates.filter { candidate in
            [candidate.node.name, candidate.node.value ?? "", candidate.node.role].contains { $0.lowercased().contains(needle) }
        }
        // Stable by position within a rank, so the page order survives; what is on screen comes first.
        let ranked = matching.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element.node)
        let selected = Array(ranked.prefix(nodeBudget))
        let filtered = !needle.isEmpty
        return SemanticPage(selected: selected, outline: outline(selected), complete: ranked.count <= nodeBudget && !filtered, totalNodes: nodes.count,
                            omittedHidden: hidden, omittedNoLayout: noLayout, omittedBudget: max(ranked.count - nodeBudget, 0), scope: filtered ? "query" : "page")
    }

    // MARK: DOM index

    /// The DOM snapshot keeps every string once and refers to it by position, in columns per node.
    static func index(_ dom: JSONValue) -> [Int: DOMMeta] {
        let strings = (dom["strings"]?.array ?? []).map { $0.string ?? "" }
        func string(_ index: Int) -> String { strings.indices.contains(index) ? strings[index] : "" }
        var result: [Int: DOMMeta] = [:]
        for (documentIndex, document) in (dom["documents"]?.array ?? []).enumerated() {
            let nodes = document["nodes"]
            let backend = ints(nodes?["backendNodeId"]), names = ints(nodes?["nodeName"])
            let attributes = nodes?["attributes"]?.array ?? []
            let clickable = Set(ints(nodes?["isClickable"]?["index"]))
            var local: [Int: DOMMeta] = [:]
            for position in backend.indices {
                var entry = DOMMeta(tag: names.indices.contains(position) ? string(names[position]).lowercased() : "", clickable: clickable.contains(position), document: documentIndex)
                let pairs = attributes.indices.contains(position) ? ints(attributes[position]) : []
                for pair in stride(from: 0, to: pairs.count - 1, by: 2) { entry.attributes[string(pairs[pair]).lowercased()] = string(pairs[pair + 1]) }
                local[position] = entry
            }
            let layout = document["layout"]
            let layoutNodes = ints(layout?["nodeIndex"]), boxes = layout?["bounds"]?.array ?? [], styleRows = layout?["styles"]?.array ?? []
            for row in layoutNodes.indices where local[layoutNodes[row]] != nil {
                let box = boxes.indices.contains(row) ? doubles(boxes[row]) : []
                if box.count == 4 { local[layoutNodes[row]]?.bounds = CGRect(x: box[0], y: box[1], width: box[2], height: box[3]) }
                let values = styleRows.indices.contains(row) ? ints(styleRows[row]) : []
                for (offset, name) in computedStyles.enumerated() where values.indices.contains(offset) { local[layoutNodes[row]]?.styles[name] = string(values[offset]) }
            }
            for position in backend.indices { if let entry = local[position] { result[backend[position]] = entry } }
        }
        return result
    }

    private static func classify(_ dom: DOMMeta?, viewport: CGRect?) -> String {
        guard let dom else { return "unknown" }
        if dom.styles["display"] == "none" || ["hidden", "collapse"].contains(dom.styles["visibility"] ?? "") { return "css_hidden" }
        guard let bounds = dom.bounds, bounds.width > 0, bounds.height > 0 else { return "no_layout" }
        // Boxes of an embedded document are in that document's own space, which the viewport does not describe.
        guard let viewport, dom.document == 0 else { return "unknown" }
        if bounds.intersects(viewport) { return "in_viewport" }
        return bounds.intersects(viewport.insetBy(dx: -nearViewportMargin, dy: -nearViewportMargin)) ? "near_viewport" : "offscreen"
    }

    private static func rank(_ visibility: String) -> Int {
        switch visibility {
        case "in_viewport": 0
        case "near_viewport": 1
        case "offscreen": 2
        default: 3
        }
    }

    // MARK: Roles, actions, states

    private static func actions(role: String, dom: DOMMeta?, states: [String: JSONValue]) -> [String] {
        guard states["disabled"] != .bool(true) else { return [] }
        var actions: [String] = []
        let tag = dom?.tag ?? ""
        let type = dom?.attributes["type"]?.lowercased()
        if clickRoles.contains(role) { actions.append("click") }
        // The tree names the kind of editing ("plaintext", "richtext") rather than a Boolean.
        let editable = states["editable"] == .bool(true) || (states["editable"]?.string).map { $0 != "false" } ?? false
        let fileInput = tag == "input" && type == "file"
        if fileInput { actions.append("upload") }
        else if typeRoles.contains(role) || tag == "textarea" || (tag == "input" && !["button", "submit", "reset", "checkbox", "radio", "image", "range", "color"].contains(type ?? "")) || editable {
            actions.append("type")
        }
        if actions.isEmpty, let dom, dom.clickable || dom.attributes["onclick"] != nil, !["html", "body"].contains(tag) { actions.append("click") }
        return actions
    }

    private static func isContent(role: String, name: String, parentRole: String?) -> Bool {
        guard !name.isEmpty else { return false }
        if contentRoles.contains(role) { return true }
        return role == "statictext" && (parentRole.map { textHostRoles.contains($0) } ?? true)
    }

    private static func stateMap(_ node: JSONValue, dom: DOMMeta?) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        for property in node["properties"]?.array ?? [] {
            guard let name = property["name"]?.string, states.contains(name), let value = property["value"]?["value"] else { continue }
            // The accessibility tree writes a check as the text "true", "false" or "mixed"; a model should read a Boolean wherever one fits.
            switch value.string {
            case "true": result[name] = .bool(true)
            case "false": result[name] = .bool(false)
            default: result[name] = value
            }
        }
        if dom?.tag == "input", dom?.attributes["type"]?.lowercased() == "password" { result["protected"] = .bool(true) }
        return result
    }

    // MARK: Output

    private static func outline(_ nodes: [SemanticNode]) -> String {
        nodes.prefix(outlineLines).map { "- \($0.role)\($0.name.isEmpty ? "" : ": " + clip($0.name, outlineLineLimit))" }.joined(separator: "\n")
    }

    // MARK: Values

    private static func text(_ value: JSONValue?) -> String { value?["value"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

    private static func scalar(_ value: JSONValue?) -> String? {
        switch value?["value"] {
        case .string(let text): text
        case .number(let number): number.rounded() == number ? String(Int(number)) : String(number)
        case .bool(let flag): flag ? "true" : "false"
        default: nil
        }
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.count > limit ? String(collapsed.prefix(limit)) + "…" : collapsed
    }

    private static func ints(_ value: JSONValue?) -> [Int] { (value?.array ?? []).compactMap(\.integer) }
    private static func doubles(_ value: JSONValue?) -> [Double] { (value?.array ?? []).compactMap(\.double) }
}

extension SemanticPage {
    /// The reply body of `get_browser_state` for a tab. `refs` are the nodes with something to do, `content_refs` the rest.
    func json(target: String, tab: String, snapshot: String, url: String, title: String) -> [String: JSONValue] {
        func listed(_ indices: [Int]) -> JSONValue {
            .array(indices.map { index in
                guard case .object(var node) = selected[index].json else { return .null }
                node["ref"] = .string("\(snapshot):\(index)")
                return .object(node)
            })
        }
        let actionable = selected.indices.filter { !selected[$0].actions.isEmpty }
        let content = selected.indices.filter { selected[$0].actions.isEmpty }
        return [
            "status": .string("ok"), "mode": .string("snapshot"), "target_id": .string(target), "tab_id": .string(tab),
            "snapshot": .object([
                "id": .string(snapshot), "format": .string("semantic_v2"), "complete": .bool(complete), "scope": .string(scope),
                "selected_nodes": .int(selected.count), "total_nodes": .int(totalNodes), "node_budget": .int(SemanticSnapshotBuilder.nodeBudget),
                "omitted": .object(["css_hidden": .int(omittedHidden), "offscreen": .int(0), "page_occluded": .int(0), "no_layout": .int(omittedNoLayout),
                                    "unknown": .int(0), "budget": .int(omittedBudget), "unprovable_frame": .int(0), "not_rendered": .int(0)]),
                "continuation": .null
            ]),
            "page": .object(["url": .string(url), "title": .string(title)]),
            "outline": .string(outline),
            "refs": listed(actionable), "content_refs": listed(content),
            "oopif": .object(["status": .string("none"), "frames": .array([])])
        ]
    }
}
