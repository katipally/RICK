import ApplicationServices
import Foundation

/// What pressing an element did. Everything here is synchronous accessibility IPC, so callers run it through `bounded`.
enum PressResult: Sendable, Equatable {
    /// `route` names the accessibility action or attribute that was used.
    case done(route: String, effect: String)
    /// The element has no press-like action and cannot be selected; only a pointer can click it.
    case noRoute
    case failed(ElementOutcome)
}

struct ClickResult: Sendable, Equatable {
    var label: String
    var disabled: Bool
    var press: PressResult?
}

enum ElementActions {
    /// A control answers the first of these it lists.
    static let pressOrder = ["AXPress", "AXPick", "AXConfirm", "AXOpen"]
    /// Roles whose value flips when pressed, which is how a press proves itself.
    static let toggleRoles: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXDisclosureTriangle"]
    /// Seconds a toggle gets to repaint its value before it is read back.
    static let toggleSettle = 0.05

    static func click(_ element: any ComputerElement) -> ClickResult {
        let node = element.node()
        let label = node.label.isEmpty ? node.role : node.label
        guard node.enabled else { return ClickResult(label: label, disabled: true, press: nil) }
        return ClickResult(label: label, disabled: false, press: press(element, role: node.role))
    }

    static func press(_ element: any ComputerElement, role: String) -> PressResult {
        let advertised = element.actions()
        if let action = pressOrder.first(where: advertised.contains) {
            let before = element.controlState().value
            switch element.perform(action) {
            case .done:
                guard toggleRoles.contains(role) else { return .done(route: action, effect: "unverifiable") }
                Thread.sleep(forTimeInterval: toggleSettle)
                return .done(route: action, effect: element.controlState().value != before ? "confirmed" : "unverifiable")
            case .unsupported: break
            case let failure: return .failed(failure)
            }
        }
        // Rows, cells and images are chosen, not pressed.
        if element.isSettable(kAXSelectedAttribute) {
            switch element.write(kAXSelectedAttribute, flag: true) {
            case .done: return .done(route: kAXSelectedAttribute, effect: element.text(kAXSelectedAttribute) == "1" ? "confirmed" : "unverifiable")
            case .unsupported: break
            case let failure: return .failed(failure)
            }
        }
        return .noRoute
    }
}

// MARK: set_value

enum ValueWrite: Sendable, Equatable {
    case written(verified: Bool)
    /// The value cannot be written through accessibility, or is not a value this control takes.
    case refused(String)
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

    static func set(_ value: String, on element: any ComputerElement) -> ValueWrite {
        let role = element.node().role
        if choiceRoles.contains(role) { return choose(value, in: element) }
        guard element.isSettable(kAXValueAttribute) else {
            return .refused("This element's value is read-only to accessibility. Click it, or use type_text for a text field.")
        }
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

enum TextInsertion: Sendable, Equatable {
    case inserted(effect: String)
    /// The write went through and the field is the same; the app took it and dropped it, as Chromium does.
    case unchanged
    /// The element cannot take selected text through accessibility.
    case unsupported
    case unreachable
    /// There is no focused element to write to.
    case noElement
}

enum TextInput {
    /// An `AXSelectedText` write to a terminal never reaches the process, so terminals are typed into key by key.
    static func isTerminal(_ bundleID: String) -> Bool { KnownApps.terminals.contains(bundleID.lowercased()) }

    static func insert(_ text: String, into element: any ComputerElement) -> TextInsertion {
        guard element.isSettable(kAXSelectedTextAttribute) else { return .unsupported }
        let before = element.text(kAXValueAttribute)
        switch element.write(kAXSelectedTextAttribute, text: text) {
        case .done: break
        case .unreachable: return .unreachable
        default: return .unsupported
        }
        guard let before, let after = element.text(kAXValueAttribute) else { return .inserted(effect: "unverifiable") }
        return after == before ? .unchanged : .inserted(effect: "confirmed")
    }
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
                case .absent: return fail(absence(path[position], prefix: Array(path[..<position]), titles: titles))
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

    /// An exact title first, then one that differs only in case; looser guesses would run a different command.
    static func pick(_ titles: [String], _ segment: String) -> Match {
        let wanted = key(segment)
        guard !wanted.isEmpty else { return .absent }
        func hits(_ same: (String) -> Bool) -> Match {
            let found = titles.indices.filter { same(key(titles[$0])) }
            return found.count == 1 ? .one(found[0]) : found.isEmpty ? .absent : .ambiguous
        }
        let exact = hits { $0 == wanted }
        return exact == .absent ? hits { $0.lowercased() == wanted.lowercased() } : exact
    }

    /// Three periods read as the ellipsis macOS menu titles use.
    static func key(_ title: String) -> String { title.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "...", with: "\u{2026}") }

    /// AppKit puts an untitled `AXMenu` between an item and its submenu items; paths name visible labels, so it is transparent.
    static func semanticChildren(of element: any ComputerElement) -> [any ComputerElement] {
        element.children().flatMap { child in child.node().role == "AXMenu" ? child.children() : [child] }
    }

    private static func absence(_ segment: String, prefix: [String], titles: [String]) -> String {
        let shown = titles.map(key).filter { !$0.isEmpty }
        let listed = shown.prefix(listedTitles).map { "\"\($0)\"" }.joined(separator: ", ")
        let where_ = prefix.isEmpty ? "in the menu bar" : "under \(prefix.joined(separator: " > "))"
        return "no menu item \"\(segment)\" \(where_). Items there: \(listed.isEmpty ? "none" : listed)\(shown.count > listedTitles ? ", and \(shown.count - listedTitles) more" : "")"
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
