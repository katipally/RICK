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
}

/// The accessibility surface the engine needs. The system implements it with AXUIElement;
/// tests implement it with a fake tree.
protocol UIElementRef: Sendable {
    func node() -> UINode
    func children() -> [any UIElementRef]
    func related(_ attribute: String) -> (any UIElementRef)?
    /// A string attribute, or the address of a URL one. Nil when the element has none.
    func attribute(_ name: String) -> String?
}

extension UIElementRef {
    func attribute(_ name: String) -> String? { nil }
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

extension String {
    /// Case, diacritic and ellipsis insensitive form used for every text comparison.
    var folded: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "…", with: "...")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum ElementSearch {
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
}
