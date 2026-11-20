import ApplicationServices
import Foundation

enum ElementActions {
    /// Roles whose value flips when pressed, which is how a click on one proves itself.
    static let toggleRoles: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXDisclosureTriangle"]
}

// MARK: set_value

enum ValueWrite: Sendable, Equatable {
    case written(verified: Bool)
    /// A page took the write, but its own copy of the value is what the user sees and accessibility only mirrors it; `reverted` says the mirror no longer holds the value.
    case unproven(reverted: Bool)
    /// The value cannot be written through accessibility, or is not a value this control takes.
    case refused(String)
    /// A multi-line text view already holds this many characters, which a write would replace.
    case wouldReplace(characters: Int)
    case failed(ElementOutcome)
}

enum ElementValues {
    static let numberRoles: Set<String> = ["AXSlider", "AXStepper", "AXIncrementor", "AXScrollBar", "AXLevelIndicator"]
    static let flagRoles: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch"]
    static let choiceRoles: Set<String> = ["AXPopUpButton", "AXMenuButton"]
    /// Seconds a pop-up menu gets to build before its items are read, and the deepest it is searched.
    static let popupSettle = 0.15
    static let popupDepth = 3
    private static let on: Set<String> = ["1", "true", "on", "yes"], off: Set<String> = ["0", "false", "off", "no"]

    /// Seconds a page gets to take back a value it did not accept, before the field is read again.
    static let webSettle = 0.1

    static func set(_ value: String, on element: any ComputerElement, web: Bool = false) -> ValueWrite {
        let role = element.node().role
        if choiceRoles.contains(role) { return choose(value, in: element) }
        guard element.isSettable(kAXValueAttribute) else {
            return .refused("This element's value is read-only to accessibility. Click it, or use type_text for a text field.")
        }
        if role == kAXTextAreaRole, let held = element.text(kAXValueAttribute), !held.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .wouldReplace(characters: held.count) }
        let written: ElementOutcome
        if numberRoles.contains(role) {
            guard let number = Double(value.trimmingCharacters(in: .whitespaces)) else { return .refused("\(role) takes a number; \"\(value)\" is not one.") }
            written = element.write(kAXValueAttribute, number: number)
        } else if flagRoles.contains(role) {
            let word = value.trimmingCharacters(in: .whitespaces).lowercased()
            guard on.contains(word) || off.contains(word) else { return .refused("\(role) takes on or off (1 or 0); \"\(value)\" is neither.") }
            written = element.write(kAXValueAttribute, flag: on.contains(word))
        } else {
            written = element.write(kAXValueAttribute, text: value)
        }
        switch written {
        case .done where web:
            Thread.sleep(forTimeInterval: webSettle)
            return .unproven(reverted: !matches(element.text(kAXValueAttribute), value, role: role))
        case .done: return .written(verified: matches(element.text(kAXValueAttribute), value, role: role))
        case .unsupported: return .refused("The app refused to take that value.")
        case let failure: return .failed(failure)
        }
    }

    static func matches(_ read: String?, _ wanted: String, role: String) -> Bool {
        guard let read else { return false }
        if numberRoles.contains(role) { return Double(read) == Double(wanted.trimmingCharacters(in: .whitespaces)) }
        if flagRoles.contains(role) { return on.contains(read.lowercased()) == on.contains(wanted.trimmingCharacters(in: .whitespaces).lowercased()) }
        return read == wanted
    }

    /// A pop-up has no writable value: it is opened and the item with that title is pressed.
    private static func choose(_ title: String, in popup: any ComputerElement) -> ValueWrite {
        switch popup.perform("AXPress") {
        case .done: break
        case .unsupported: return .refused("This pop-up cannot be opened through accessibility.")
        case let failure: return .failed(failure)
        }
        Thread.sleep(forTimeInterval: popupSettle)
        let wanted = title.folded
        guard let item = item(titled: wanted, under: popup, depth: popupDepth) else {
            _ = (popup.children().first { $0.node().role == "AXMenu" } ?? popup).perform("AXCancel")
            return .refused("The pop-up has no item titled \"\(title)\".")
        }
        switch item.perform("AXPress") {
        case .done: return .written(verified: popup.controlState().value.folded == wanted)
        case .unsupported: return .refused("The pop-up item \"\(title)\" cannot be chosen through accessibility.")
        case let failure: return .failed(failure)
        }
    }

    private static func item(titled wanted: String, under element: any ComputerElement, depth: Int) -> (any ComputerElement)? {
        guard depth > 0 else { return nil }
        for child in element.children() {
            let node = child.node()
            if node.role == "AXMenuItem", node.title.folded == wanted { return child }
            if let found = item(titled: wanted, under: child, depth: depth - 1) { return found }
        }
        return nil
    }
}

// MARK: type_text

enum TextInput {
    /// An `AXSelectedText` write to a terminal never reaches the process, so terminals are typed into key by key.
    static func isTerminal(_ bundleID: String) -> Bool { KnownApps.terminals.contains(bundleID.lowercased()) }
}

// MARK: invoke_menu

enum MenuInvocation: Sendable, Equatable {
    case invoked
    /// Nothing was pressed: the path does not lead to an item, or the item cannot be pressed.
    case unavailable(String)
    /// A press failed after earlier ones opened menus; `closed` says whether they were dismissed.
    case failed(String, closed: Bool)
}

enum MenuPath {
    static let maxSegments = 16
    /// Most items a missed segment lists, so a long menu cannot flood the reply.
    static let listedTitles = 40
    /// Seconds a menu gets to build before the next hop reads it.
    static let hopPause = 0.08
    private static let hopActions = ["AXPress", "AXPick", "AXShowMenu", "AXOpen"]
    private static let finalActions = ["AXPress", "AXPick", "AXConfirm"]

    static func normalized(_ path: [String]) -> String? {
        guard (1...maxSegments).contains(path.count) else { return "path must contain between 1 and \(maxSegments) segments" }
        guard let empty = path.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        return "path segment \(empty) is empty"
    }

    /// The menu bar, else the status items of an app that has only those, so a menu-bar app's menu is a path like any other.
    static func menuBar(of app: any ComputerElement) -> (any ComputerElement)? { app.element(kAXMenuBarAttribute) ?? app.element("AXExtrasMenuBar") }

    /// Each hop is resolved again from the live menu bar, because opening a menu can replace its elements.
    /// O(path length * items per level) element reads.
    static func invoke(app: any ComputerElement, path: [String]) -> MenuInvocation {
        var pressed = false
        func fail(_ message: String) -> MenuInvocation { pressed ? .failed(message, closed: dismiss(app, top: path[0])) : .unavailable(message) }
        for depth in path.indices {
            guard let bar = menuBar(of: app) else { return fail("the app exposes no menu bar") }
            var current = bar
            for position in 0...depth {
                let children = semanticChildren(of: current)
                let titles = children.map { $0.node().title }
                switch pick(titles, path[position]) {
                case .one(let index): current = children[index]
                case .ambiguous: return fail("\"\(path[position])\" matches more than one item at level \(position + 1)")
                case .absent: return fail(absence(path[position], prefix: Array(path[..<position]), items: children, bar: bar))
                }
            }
            guard current.node().enabled else { return fail("\"\(path[depth])\" is disabled") }
            let advertised = current.actions()
            guard let action = (depth + 1 == path.count ? finalActions : hopActions).first(where: advertised.contains) else {
                return fail("\"\(path[depth])\" has no usable menu action")
            }
            pressed = true
            guard current.perform(action) == .done else { return fail("the \"\(path[depth])\" press failed") }
            if depth + 1 < path.count { Thread.sleep(forTimeInterval: hopPause) }
        }
        return .invoked
    }

    /// What a menu holds, read without opening it: the title of each item, and `(off)` for one that is disabled. Separators have no title and are left out.
    /// Nil when the menu bar has no such top-level menu. O(items).
    static func listing(app: any ComputerElement, menu: String) -> [String]? {
        guard let bar = menuBar(of: app) else { return nil }
        let tops = semanticChildren(of: bar)
        guard case .one(let index) = pick(tops.map { $0.node().title }, menu) else { return nil }
        return semanticChildren(of: tops[index]).map { item -> String in
            let node = item.node()
            return node.title.isEmpty ? "" : node.enabled ? node.title : node.title + " (off)"
        }.filter { !$0.isEmpty }
    }

    enum Match: Equatable { case one(Int), ambiguous, absent }

    /// An exact title first, then one that matches ignoring case and a trailing ellipsis, then the one title that starts with the segment; a prefix shared by several titles is ambiguous.
    static func pick(_ titles: [String], _ segment: String) -> Match {
        let wanted = key(segment), wantedStem = stem(segment)
        guard !wantedStem.isEmpty else { return .absent }
        let stems = titles.map(stem)
        let tiers: [(Int) -> Bool] = [{ key(titles[$0]) == wanted }, { stems[$0] == wantedStem }, { stems[$0].hasPrefix(wantedStem) }]
        for same in tiers {
            let found = titles.indices.filter(same)
            if !found.isEmpty { return found.count == 1 ? .one(found[0]) : .ambiguous }
        }
        return .absent
    }

    /// Three periods read as the ellipsis macOS menu titles use.
    static func key(_ title: String) -> String { title.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "...", with: "\u{2026}") }

    /// A title folded for case and accents, without the ellipsis that marks an item as opening a dialog.
    static func stem(_ title: String) -> String {
        let folded = title.folded
        return (folded.hasSuffix("...") ? String(folded.dropLast(3)) : folded).trimmingCharacters(in: .whitespaces)
    }

    /// AppKit puts an untitled `AXMenu` between an item and its submenu items; paths name visible labels, so it is transparent.
    static func semanticChildren(of element: any ComputerElement) -> [any ComputerElement] {
        element.children().flatMap { child in child.node().role == "AXMenu" ? child.children() : [child] }
    }

    /// Levels below the menu bar that a search for a missing item reads, which reaches Format > Font > Bold.
    static let searchDepth = 3
    /// Most items the search reads, so a huge menu bar costs a bounded number of accessibility reads.
    static let searchItems = 400
    static let suggestions = 3

    /// Full paths of the items titled like `segment` anywhere in the menu bar down to `searchDepth` levels. One walk of the menu tree, at most `searchItems` items read: O(min(items, searchItems)).
    static func paths(to segment: String, in bar: any ComputerElement) -> [String] {
        let wanted = stem(segment)
        guard !wanted.isEmpty else { return [] }
        var budget = searchItems, found: [String] = []
        func walk(_ menu: any ComputerElement, above: [String]) {
            for item in semanticChildren(of: menu) where budget > 0 && found.count < suggestions {
                budget -= 1
                let title = key(item.node().title)
                guard !title.isEmpty else { continue }
                let path = above + [title]
                if stem(title) == wanted { found.append(path.joined(separator: " > ")) }
                if path.count < searchDepth { walk(item, above: path) }
            }
        }
        walk(bar, above: [])
        return found
    }

    private static func absence(_ segment: String, prefix: [String], items: [any ComputerElement], bar: any ComputerElement) -> String {
        let shown = items.filter { !key($0.node().title).isEmpty }
        let listed = shown.prefix(listedTitles).map { item -> String in
            let title = key(item.node().title)
            return "\"\(!prefix.isEmpty && item.children().contains { $0.node().role == "AXMenu" } ? title + " >" : title)\""
        }.joined(separator: ", ")
        let where_ = prefix.isEmpty ? "in the menu bar" : "under \(prefix.joined(separator: " > "))"
        let didYouMean = paths(to: segment, in: bar)
        return "no menu item \"\(segment)\" \(where_)." + (didYouMean.isEmpty ? "" : " Did you mean \(didYouMean.joined(separator: " or "))?")
            + " Items there: \(listed.isEmpty ? "none" : listed)\(shown.count > listedTitles ? ", and \(shown.count - listedTitles) more" : "")"
    }

    /// The frame of the enabled item `path` leads to, read from the live menu bar and not pressed. Nil when a segment is missing, ambiguous or disabled, or has no frame.
    static func frame(app: any ComputerElement, path: [String]) -> CGRect? {
        var current = menuBar(of: app)
        for segment in path {
            guard let level = current else { return nil }
            let children = semanticChildren(of: level)
            guard case .one(let index) = pick(children.map { $0.node().title }, segment) else { return nil }
            current = children[index]
        }
        guard let node = current?.node(), node.enabled else { return nil }
        return node.frame
    }

    /// Closes what a failed path opened, so the app is not left tracking a menu that swallows the next command.
    static func dismiss(_ app: any ComputerElement, top: String) -> Bool {
        guard let bar = menuBar(of: app),
              let item = semanticChildren(of: bar).first(where: { key($0.node().title) == key(top) }) else { return false }
        let menu = item.children().first { $0.node().role == "AXMenu" } ?? item
        return menu.perform("AXCancel") == .done
    }
}
