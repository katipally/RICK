import ApplicationServices
import CoreGraphics
import Foundation

/// One element's attributes, read in a single call.
struct UINode: Sendable, Equatable {
    var role = ""
    var subrole = ""
    var title = ""
    var value = ""
    var desc = ""
    var identifier = ""
    var placeholder = ""
    var enabled = true
    var focused = false
    var frame: CGRect?

    var isSecure: Bool { subrole == kAXSecureTextFieldSubrole }
    /// What a person would call this element.
    var label: String { title.isEmpty ? (desc.isEmpty ? (role == kAXStaticTextRole ? value : "") : desc) : title }
    var isActionable: Bool { Self.actionableRoles.contains(role) }
    /// Shown or acted on by a person, as opposed to layout containers.
    var isMeaningful: Bool { isActionable || !label.isEmpty || !value.isEmpty }

    static let actionableRoles: Set<String> = [
        kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole, kAXComboBoxRole,
        kAXTextFieldRole, kAXTextAreaRole, kAXMenuItemRole, kAXMenuBarItemRole, kAXSliderRole,
        kAXDisclosureTriangleRole, kAXIncrementorRole, "AXLink"
    ]
}

enum UIValue: Sendable { case text(String), flag(Bool), number(Double) }

/// The accessibility surface the engine needs. The system implements it with AXUIElement;
/// tests implement it with a fake tree.
protocol UIElementRef: Sendable {
    func node() -> UINode
    func children() -> [any UIElementRef]
    func actions() -> [String]
    func perform(_ action: String) -> Bool
    func set(_ attribute: String, _ value: UIValue) -> Bool
    func number(_ attribute: String) -> Double?
    func related(_ attribute: String) -> (any UIElementRef)?
    func isSame(as other: any UIElementRef) -> Bool
    func selectedText() -> String?
    func string(_ attribute: String) -> String?
}

extension UIElementRef {
    func selectedText() -> String? { nil }
    /// A text attribute in full, because `node()` cuts values at 400 characters.
    func string(_ attribute: String) -> String? { nil }
}

/// Wall-clock and node limits for one walk. AX calls are IPC to another process, so every walk is bounded.
struct WalkBudget: Sendable {
    var maxNodes = 4000
    var deadline: ContinuousClock.Instant
    private(set) var visited = 0
    private let now: @Sendable () -> ContinuousClock.Instant
    var exhausted: Bool { visited >= maxNodes || now() >= deadline }
    /// `now` is injectable so tests can walk a huge tree against a fake clock.
    init(seconds: Double, maxNodes: Int = 4000, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now; deadline = now() + .milliseconds(Int(seconds * 1000)); self.maxNodes = maxNodes
    }
    mutating func spend() -> Bool {
        guard !exhausted else { return false }
        visited += 1
        return true
    }
}

/// Stable element reference: child indices from the app element plus a short fingerprint of
/// role and label, e.g. `0.3.1~1c9f9f2c`. The fingerprint lets a ref survive siblings shifting.
struct ElementRef: Equatable, Sendable {
    var path: [Int]
    var fingerprint: String

    var text: String { path.map(String.init).joined(separator: ".") + "~" + fingerprint }

    init(path: [Int], node: UINode) { self.path = path; fingerprint = Self.fingerprint(node) }

    init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "~", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        let indices = parts[0].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !indices.isEmpty, indices.allSatisfy({ ($0 ?? -1) >= 0 }) else { return nil }
        path = indices.compactMap { $0 }; fingerprint = String(parts[1])
    }

    /// FNV-1a, so a ref means the same thing across launches. Values are excluded because they change.
    static func fingerprint(_ node: UINode) -> String {
        var hash: UInt32 = 2_166_136_261
        for byte in "\(node.role)|\(node.label.folded)".utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return String(hash, radix: 16).leftPadded(to: 8)
    }
}

extension String {
    /// Case, diacritic and ellipsis insensitive form used for every text comparison.
    var folded: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "…", with: "...")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    fileprivate func leftPadded(to count: Int) -> String { String(repeating: "0", count: max(0, count - self.count)) + self }
}

struct ElementMatch: Sendable {
    let ref: ElementRef
    let node: UINode
    let score: Int
}

struct FindResult: Sendable {
    var matches: [ElementMatch]
    var scanned: Int
    var truncated: Bool
}

enum ElementSearch {
    /// Pagination size: ranked results stay compact for a 16K context.
    static let pageSize = 8

    /// Depth-first walk in document order, menu bars last so truncation never hides window content.
    static func walk(_ root: any UIElementRef, path: [Int] = [], budget: inout WalkBudget,
                     visit: (any UIElementRef, [Int], UINode) -> Void) {
        guard budget.spend() else { return }
        let node = root.node()
        visit(root, path, node)
        guard !node.isSecure else { return }
        let children = root.children()
        var menuBars: [(Int, any UIElementRef)] = []
        for (index, child) in children.enumerated() {
            if path.isEmpty, child.node().role == kAXMenuBarRole { menuBars.append((index, child)); continue }
            walk(child, path: path + [index], budget: &budget, visit: visit)
        }
        for (index, bar) in menuBars { walk(bar, path: path + [index], budget: &budget, visit: visit) }
    }

    static func find(in root: any UIElementRef, scope: [Int] = [], query: String, role: String, budget: inout WalkBudget) -> FindResult {
        let scoped = (try? ElementResolver.descend(root, scope)) ?? root
        let needle = query.folded
        let wantedRole = RoleFilter(role)
        var found: [ElementMatch] = []
        var order = 0
        walk(scoped, path: scope, budget: &budget) { _, path, node in
            order += 1
            guard !path.isEmpty, wantedRole.accepts(node) else { return }
            guard let score = Self.score(node, needle: needle) else { return }
            found.append(ElementMatch(ref: ElementRef(path: path, node: node), node: node, score: score * 1000 - order))
        }
        found.sort { $0.score > $1.score }
        return FindResult(matches: found, scanned: budget.visited, truncated: budget.exhausted)
    }

    /// Text relevance times field weight, plus a small bonus for things a person can operate.
    static func score(_ node: UINode, needle: String) -> Int? {
        let operable = (node.isActionable ? 8 : 0) + (node.enabled ? 4 : -15) + (node.role == kAXMenuItemRole ? -10 : 0)
        if needle.isEmpty { return node.isMeaningful ? 10 + operable : nil }
        let fields: [(String, Double)] = [(node.title, 1), (node.desc, 0.9), (node.value, 0.6), (node.identifier, 0.5)]
        let best = fields.compactMap { text, weight -> Double? in
            textScore(text.folded, needle).map { Double($0) * weight }
        }.max()
        return best.map { Int($0) + operable }
    }

    static func textScore(_ text: String, _ needle: String) -> Int? {
        guard !text.isEmpty else { return nil }
        if text == needle { return 100 }
        if text.hasPrefix(needle) { return 85 }
        if text.range(of: "\\b" + NSRegularExpression.escapedPattern(for: needle), options: .regularExpression) != nil { return 70 }
        if text.contains(needle) { return 55 }
        let words = needle.split(whereSeparator: \.isWhitespace)
        return words.count > 1 && words.allSatisfy({ text.contains($0) }) ? 45 : nil
    }
}

/// Maps the words a model uses ("button", "field") onto AX roles.
struct RoleFilter {
    private let wanted: Set<String>
    init(_ text: String) {
        let word = text.folded.replacingOccurrences(of: " ", with: "")
        let key = word.hasPrefix("ax") ? String(word.dropFirst(2)) : word
        let aliases: [String: Set<String>] = [
            "field": ["textfield", "textarea", "combobox", "searchfield"], "input": ["textfield", "textarea", "combobox", "searchfield"],
            "textbox": ["textfield", "textarea", "combobox", "searchfield"], "text": ["statictext", "textfield", "textarea"],
            "label": ["statictext"], "menu": ["menuitem", "menubaritem"], "toggle": ["checkbox", "radiobutton"],
            "dropdown": ["popupbutton", "combobox", "menubutton"], "tab": ["radiobutton", "tabgroup"]
        ]
        wanted = key.isEmpty ? [] : aliases[key] ?? [key]
    }
    func accepts(_ node: UINode) -> Bool {
        guard !wanted.isEmpty else { return true }
        let role = node.role.lowercased().replacingOccurrences(of: "ax", with: "", options: .anchored)
        return wanted.contains(role) || (wanted.contains("searchfield") && node.subrole == kAXSearchFieldSubrole)
    }
}

enum ElementError: Error, Equatable, LocalizedError {
    case malformed(String)
    case gone(String)
    case ambiguous(String)
    var errorDescription: String? {
        switch self {
        case .malformed(let text): "‘\(text)’ is not an element ref. Use a ref exactly as returned by find or windows."
        case .gone(let text): "Element \(text) is gone or changed. Run find again for a fresh ref."
        case .ambiguous(let text): "Element \(text) moved and several controls look identical now, so Rick will not guess. Run find again for a fresh ref."
        }
    }
}

enum ElementResolver {
    struct Resolved { let element: any UIElementRef; let node: UINode; let ref: ElementRef; let moved: Bool }

    static func descend(_ root: any UIElementRef, _ path: [Int]) throws -> any UIElementRef {
        var current = root
        for index in path {
            let children = current.children()
            guard children.indices.contains(index) else { throw ElementError.gone(path.map(String.init).joined(separator: ".")) }
            current = children[index]
        }
        return current
    }

    /// Every element along `path`, outermost first. Stops early where the path no longer exists.
    static func chain(_ root: any UIElementRef, _ path: [Int]) -> [any UIElementRef] {
        var result: [any UIElementRef] = []
        var current = root
        for index in path {
            let children = current.children()
            guard children.indices.contains(index) else { break }
            current = children[index]
            result.append(current)
        }
        return result
    }

    /// Follows the path and checks the fingerprint. When siblings shifted, takes the one sibling with the
    /// same fingerprint, then falls back to a bounded search below the parent. Several candidates are refused.
    static func resolve(_ text: String, root: any UIElementRef, budget: inout WalkBudget) throws -> Resolved {
        guard let ref = ElementRef(text) else { throw ElementError.malformed(text) }
        if let exact = try? descend(root, ref.path) {
            let node = exact.node()
            if ElementRef.fingerprint(node) == ref.fingerprint { return Resolved(element: exact, node: node, ref: ref, moved: false) }
        }
        let parentPath = Array(ref.path.dropLast())
        guard !ref.path.isEmpty, let parent = try? descend(root, parentPath) else { throw ElementError.gone(text) }
        let siblings = parent.children().enumerated().compactMap { index, child -> (Int, any UIElementRef, UINode)? in
            let node = child.node()
            return ElementRef.fingerprint(node) == ref.fingerprint ? (index, child, node) : nil
        }
        if siblings.count > 1 { throw ElementError.ambiguous(text) }
        if let only = siblings.first {
            return Resolved(element: only.1, node: only.2, ref: ElementRef(path: parentPath + [only.0], node: only.2), moved: true)
        }
        var hits: [Resolved] = []
        ElementSearch.walk(parent, path: parentPath, budget: &budget) { element, path, node in
            if hits.count < 2, path != parentPath, ElementRef.fingerprint(node) == ref.fingerprint {
                hits.append(Resolved(element: element, node: node, ref: ElementRef(path: path, node: node), moved: true))
            }
        }
        if hits.count > 1 { throw ElementError.ambiguous(text) }
        if let hit = hits.first { return hit }
        throw ElementError.gone(text)
    }
}

/// Menu paths such as `File > Export…`, matched through the AX menu bar without opening menus on screen.
enum MenuPath {
    static func parse(_ text: String) -> [String] {
        text.split(separator: ">", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    enum Outcome {
        case found(item: any UIElementRef, node: UINode, path: [String])
        case missing(level: String, available: [String])
    }

    static func select(_ components: [String], menuBar: any UIElementRef) -> Outcome {
        var level = menuBar
        var item: (any UIElementRef, UINode)?
        var resolved: [String] = []
        for (position, component) in components.enumerated() {
            let entries = level.children().map { ($0, $0.node()) }.filter { $0.1.role == kAXMenuItemRole || $0.1.role == kAXMenuBarItemRole }
            let wanted = component.folded
            guard let match = entries.first(where: { $0.1.title.folded == wanted })
                ?? entries.first(where: { $0.1.title.folded.hasPrefix(wanted) && position == components.count - 1 }) else {
                return .missing(level: resolved.last ?? "menu bar", available: entries.map(\.1.title).filter { !$0.isEmpty })
            }
            resolved.append(match.1.title)
            item = match
            // Each menu item holds its submenu as a single AXMenu child.
            level = match.0.children().first { $0.node().role == kAXMenuRole } ?? match.0
        }
        guard let item else { return .missing(level: "menu bar", available: []) }
        return .found(item: item.0, node: item.1, path: resolved)
    }
}

/// What changed in an app between two moments. Used to verify an action did something.
struct AppDigest: Sendable, Equatable {
    var windows: [String] = []
    var front = ""
    var focus = ""
    var focusValue = ""
    var text: Set<String> = []

    /// Short human phrases for each difference; empty when nothing observable changed.
    func changes(to after: AppDigest) -> [String] {
        var result: [String] = []
        let opened = after.windows.filter { !windows.contains($0) }
        let closed = windows.filter { !after.windows.contains($0) }
        if let title = opened.first { result.append("window opened “\(title.brief(40))”") }
        if let title = closed.first { result.append("window closed “\(title.brief(40))”") }
        if front != after.front, opened.isEmpty { result.append("front window is now “\(after.front.brief(40))”") }
        if focus != after.focus { result.append("focus moved to \(after.focus.isEmpty ? "nothing" : after.focus.brief(50))") }
        else if focusValue != after.focusValue { result.append("focused value changed") }
        let added = after.text.subtracting(text).sorted().prefix(2)
        if !added.isEmpty { result.append("new text " + added.map { "“\($0.brief(50))”" }.joined(separator: ", ")) }
        else if text != after.text { result.append("window content changed") }
        return result
    }
}

extension String {
    func brief(_ limit: Int) -> String { count > limit ? String(prefix(limit)) + "…" : self }
}

enum DigestReader {
    static func read(root: any UIElementRef, focused: (any UIElementRef)?, seconds: Double = 0.5) -> AppDigest {
        var digest = AppDigest()
        let children = root.children()
        var budget = WalkBudget(seconds: seconds, maxNodes: 500)
        for child in children {
            let node = child.node()
            guard node.role == kAXWindowRole || node.role == kAXSheetRole else { continue }
            digest.windows.append(node.title)
            if digest.front.isEmpty { digest.front = node.title }
            ElementSearch.walk(child, budget: &budget) { _, _, inner in
                if inner.role == kAXStaticTextRole || inner.role == kAXButtonRole || inner.role == kAXCheckBoxRole,
                   !inner.label.isEmpty || !inner.value.isEmpty {
                    digest.text.insert(inner.role == kAXStaticTextRole ? inner.value : [inner.label, inner.value].filter { !$0.isEmpty }.joined(separator: ": "))
                }
            }
        }
        if let focused {
            let node = focused.node()
            digest.focus = "\(node.role.dropFirst(2)) “\(node.label.brief(40))”"
            digest.focusValue = node.isSecure ? "" : String(node.value.prefix(300))
        }
        return digest
    }
}
