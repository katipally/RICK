import AppKit
import ApplicationServices
import Foundation
import RChat

extension ComputerArguments {
    var isRightClick: Bool { string("button") == "right" && (int("count") ?? 1) == 1 && (strings("modifier") ?? []).isEmpty }
    /// A left click, once, with no modifier held.
    var isPlainClick: Bool { (string("button") ?? "left") == "left" && (int("count") ?? 1) == 1 && (strings("modifier") ?? []).isEmpty }
}

extension RickComputerDriver {
    /// Seconds one accessibility action may take, over the per-call messaging timeout of the elements it touches.
    static let actionSeconds = 8.0

    static func stalled(_ what: String) -> JSONValue {
        ComputerReply.failure("\(what) did not finish: an accessibility call stopped answering. It may have partly run; read the window again before repeating.")
    }

    static func unreachable(_ pid: pid_t?) -> ComputerRefusal {
        ComputerRefusal("ax_unreachable", "The app (pid \(pid ?? 0)) did not answer accessibility, so nothing was sent. Check that Accessibility is allowed and the app is responding.", next: "check_permissions")
    }

    /// Marks `action` on Rick's cursor at the element an accessibility act is about to touch; nothing when its place is unknown.
    func show(_ action: CursorAction, _ frame: CGRect?) async {
        guard let frame, frame.width > 0, frame.height > 0 else { return }
        await input.show(action, at: CGPoint(x: frame.midX, y: frame.midY))
    }

    // MARK: click

    /// A right click on an element asks it for its context menu through accessibility; every other click goes out as real input.
    func click(_ args: ComputerArguments) async throws -> JSONValue {
        let call = try await revealed(request("click", args))
        if args.isRightClick, let hit = call.target?.resolved, let menu = try await showMenu(of: hit, call) { return menu }
        return try await posted(args, call)
    }

    /// The screen point a pixel click aims at: the screenshot pixel mapped onto the live window. Nil without a capture, a window or a pixel, or when the window was resized since.
    private func pixelPoint(_ args: ComputerArguments, _ call: ComputerInputRequest) -> CGPoint? {
        guard let target = call.target, let window = target.windowID, let capture = target.capture, let x = args.double("x"), let y = args.double("y"),
              let live = host.windows().first(where: { $0.windowID == window })?.bounds,
              let pixels = try? PixelFrame(live: live, capture: capture.pixelSize, captured: capture.bounds) else { return nil }
        return pixels.screenPoint(x: x, y: y)
    }

    /// A click that goes out as events. A right click should leave a context menu, a double or triple click a selection in text, and a click on a toggle a new value, so each is read for it:
    /// a gesture the app ignored is a suspected no-op. Any other click is sent as it is.
    private func posted(_ args: ComputerArguments, _ call: ComputerInputRequest) async throws -> JSONValue {
        guard let pid = call.target?.pid else { return try await input.click(call) }
        let host = self.host, app = ax.application(pid: pid), count = args.int("count") ?? 1
        if args.isPlainClick, let element = call.target?.resolved?.element {
            return try await observing(baseline: { ElementActions.toggleRoles.contains(element.node().role) ? element.controlState().value : nil },
                                       judge: { element.controlState().value != $0 ? .seen : .nothing }, proof: "value_changed", silent: "value_unchanged") { try await input.click(call) }
        }
        if args.string("button") == "right", count == 1 {
            return try await observing(baseline: { GestureProbe.menuState(of: pid, records: host.windows(), app: app) },
                                       judge: { GestureProbe.menu(before: $0, now: GestureProbe.menuState(of: pid, records: host.windows(), app: app)) },
                                       proof: "menu_shown", silent: "no_menu") { try await input.click(call) }
        }
        guard count >= 2, (args.string("button") ?? "left") == "left" else { return try await input.click(call) }
        let resolved = call.target?.resolved
        let point = resolved?.frame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? pixelPoint(args, call)
        return try await observing(baseline: { () -> (field: any ComputerElement, range: NSRange)? in
            guard let field = resolved?.element ?? point.flatMap({ app.hit(at: $0) }), let range = field.textSelection() else { return nil }
            return (field, range)
        }, judge: { GestureProbe.selection(before: $0.range, after: $0.field.textSelection()) }, proof: "selection_changed", silent: "selection_unchanged") { try await input.click(call) }
    }

    /// A right click on an element asks it for its context menu, which needs neither the pointer nor the front. Nil when the element offers none, so the click goes out as events.
    private func showMenu(of hit: ResolvedElement, _ call: ComputerInputRequest) async throws -> JSONValue? {
        let element = hit.element
        let lease: KeyFocusLease? = if let pid = call.target?.pid { await keyFocus.protect(pid) } else { nil }
        defer { lease?.end() }
        await show(.menu, hit.frame)
        let shown = try await bounded(Self.actionSeconds) { element.actions().contains("AXShowMenu") ? element.perform("AXShowMenu") : .unsupported }
        guard shown == .done else { return nil }
        return ComputerReply.action("Opened the context menu of [\(hit.token)].", effect: "unverifiable", ["path": .string("ax")])
    }

    // MARK: set_value

    func setValue(_ args: ComputerArguments) async throws -> JSONValue {
        guard args.string("element_token") != nil, let value = args.string("value") else {
            throw ComputerRefusal("invalid_arguments", "set_value needs element_token and value.", next: "get_window_state")
        }
        let call = try await revealed(request("set_value", args))
        guard let hit = call.target?.resolved else { throw ComputerRefusal("invalid_arguments", "set_value needs an element_token from get_window_state.", next: "get_window_state") }
        let element = hit.element
        let pid = call.target?.pid ?? 0
        await show(.value, hit.frame)
        guard let result = try await bounded(Self.actionSeconds + ElementValues.webSettle, { ElementValues.set(value, on: element, web: WebContent.isWebContent(element, pid: pid)) }) else { return Self.stalled("set_value") }
        switch result {
        case .written(let verified):
            var extra: [String: JSONValue] = ["path": .string("ax"), "verified": .bool(verified)]
            var note = ""
            if verified, let target = call.target, let marked = await markEdited(element, in: target, session: args.session) {
                extra["document_marked"] = .bool(marked)
                note = marked ? " A space and a backspace were typed so the document registers the change." : " The document may not count this as an edit, so closing it could drop the text: click the field and use type_text instead."
            }
            return ComputerReply.action("Set [\(hit.token)] to \"\(value)\".\(note)", effect: verified ? "confirmed" : "unverifiable", evidence: verified ? ["value_read_back"] : [], extra)
        case .unproven(let reverted):
            return ComputerReply.action("Wrote \"\(value)\" to [\(hit.token)] through accessibility; the page keeps its own copy.", effect: reverted ? "suspected_noop" : "unverifiable",
                                                          ["path": .string("ax"), "verified": .bool(false),
                                                           "hint": .string(reverted ? "The page took the value back, so it did not accept it. Click the field, then use type_text." : "A page can echo a value without using it. Read the window to see what the page shows; if the field is empty, click it and use type_text.")])
        case .refused(let why):
            throw ComputerRefusal("set_value_unavailable", why)
        case .wouldReplace(let characters):
            throw ComputerRefusal("set_value_would_replace", "This would replace \(characters) characters of existing text in [\(hit.token)]. Type at the caret, select what to replace first, or make a new document (Cmd-N).")
        case .failed(let failure):
            if failure == .unreachable { throw Self.unreachable(call.target?.pid) }
            return ComputerReply.failure("Setting [\(hit.token)] failed with accessibility error \(failure). It may have partly run.")
        }
    }

    /// Whether a write into `node` reaches a document that must be told it changed: a multi-line text field, not a secure one, in a window that has an `AXDocument`.
    static func needsEditMark(role: String, secure: Bool, document: String?) -> Bool {
        role == kAXTextAreaRole && !secure && document?.isEmpty == false
    }

    /// An accessibility write changes a text view without its document noticing, so a close or a save keeps the old text. One space and a backspace as keys register it, and the text is
    /// checked to be unchanged. Nil when `element` is not in a document, so nothing is sent.
    private func markEdited(_ element: any ComputerElement, in target: ComputerInputTarget, session: String) async -> Bool? {
        let before: String?? = await ComputerBlocking.run {
            let node = element.node()
            guard Self.needsEditMark(role: node.role, secure: node.isSecure, document: element.element(kAXWindowAttribute)?.text(kAXDocumentAttribute)) else { return nil }
            _ = element.write(kAXFocusedAttribute, flag: true)
            let held = element.text(kAXValueAttribute)
            _ = element.select(NSRange(location: (held ?? "").utf16.count, length: 0))
            return .some(held)
        }
        guard let before else { return nil }
        let keys = ComputerInputTarget(pid: target.pid, windowID: target.windowID, resolved: nil, capture: nil)
        for key in ["space", "delete"] {
            let reply = try? await input.pressKey(ComputerInputRequest(tool: "press_key", arguments: ComputerArguments(["key": .string(key)]), session: session, target: keys, end: nil))
            guard let reply, reply["isError"] != .bool(true) else { return false }
        }
        try? await Task.sleep(for: .milliseconds(150))
        return await ComputerBlocking.run { element.text(kAXValueAttribute) } == before
    }

    // MARK: type_text

    /// Text is typed as real keys, after the input route focuses the element with a click.
    func typeText(_ args: ComputerArguments) async throws -> JSONValue {
        guard let text = args.string("text"), !text.isEmpty else { throw ComputerRefusal("invalid_arguments", "type_text needs non-empty text.") }
        let call = try await revealed(request("type_text", args))
        guard call.target?.pid != nil else { throw ComputerRefusal("invalid_arguments", "type_text needs a pid or an element_token.", next: "get_window_state") }
        return try await input.typeText(call)
    }

    // MARK: scroll to element

    /// A scroll that names an element the window has scrolled away asks the element to scroll itself into view, which is exact where wheel notches are a guess.
    /// Nil when it was not asked for or the element cannot, so the wheel goes out as usual.
    func revealElement(_ args: ComputerArguments) async throws -> JSONValue? {
        guard args.bool("reveal") == true, let hit = try request("scroll", args).target?.resolved else { return nil }
        let element = hit.element
        let result = try await bounded(Self.actionSeconds) { () -> (ElementOutcome, CGRect?) in
            guard element.actions().contains("AXScrollToVisible") else { return (.unsupported, nil) }
            return (element.perform("AXScrollToVisible"), element.node().frame)
        }
        guard let (outcome, after) = result, outcome == .done else { return nil }
        if let after, after.width > 0 || after.height > 0 {
            await input.show(.scroll(RevealScroll.direction(from: hit.frame, to: after)), at: CGPoint(x: after.midX, y: after.midY))
        }
        return ComputerReply.action("Scrolled [\(hit.token)] into view.", effect: "unverifiable", ["path": .string("ax")])
    }

    // MARK: step a slider

    /// A scroll on a slider, stepper or scroll bar steps its value through `AXIncrement` (up, right) or `AXDecrement` (down, left), `amount` times, and reads the value back: exact where wheel
    /// notches are a guess. Nil when the call names no element or the element offers neither, so the wheel goes out as usual.
    func stepElement(_ args: ComputerArguments) async throws -> JSONValue? {
        let direction = (args.string("direction") ?? "").lowercased()
        let call = try request("scroll", args)
        guard let hit = call.target?.resolved, let up = ["up": true, "right": true, "down": false, "left": false][direction] else { return nil }
        let element = hit.element, action = up ? "AXIncrement" : "AXDecrement", times = min(max(args.int("amount") ?? 1, 1), 20)
        let stepped = try await bounded(Self.actionSeconds) { () -> (ElementOutcome, String, String)? in
            guard element.actions().contains(action) else { return nil }
            let before = element.controlState().value
            var outcome = ElementOutcome.done
            for _ in 0..<times where outcome == .done { outcome = element.perform(action) }
            return (outcome, before, element.controlState().value)
        } ?? nil
        guard let (outcome, before, after) = stepped else { return nil }
        await show(.scroll(CursorCue.Direction(rawValue: direction) ?? .down), hit.frame)
        switch outcome {
        case .done:
            let moved = after != before
            return ComputerReply.action("Stepped [\(hit.token)] \(up ? "up" : "down") \(times) time(s): value \(before) to \(after).", effect: moved ? "confirmed" : "suspected_noop", evidence: moved ? ["value_changed"] : [],
                                        ["path": .string("ax"), "value": .string(after), "hint": moved ? .null : .string("The value did not change, so it may be at its end. Read the window to see.")])
        case .unreachable: throw Self.unreachable(hit.snapshot.pid)
        default: return ComputerReply.failure("Stepping [\(hit.token)] failed with accessibility error \(outcome). It may have partly run.")
        }
    }

    // MARK: select all

    /// Command-A in a text view is made as a selection of its whole range, read back, which needs neither the keyboard nor the front: a chord often lands
    /// nowhere visible. Nil when the focus is not a text view that takes it, so the keys go out as usual.
    func selectAllText(_ args: ComputerArguments) async throws -> JSONValue? {
        let chord = Set((args.strings("keys") ?? []).map { $0.lowercased() == "command" ? "cmd" : $0.lowercased() })
        guard chord == ["cmd", "a"] else { return nil }
        let call = try request("hotkey", args)
        guard let pid = call.target?.pid else { return nil }
        let resolved = call.target?.resolved?.element, ax = self.ax
        let selected = try await bounded(Self.actionSeconds) { () -> Bool in
            guard let field = resolved ?? ax.application(pid: pid).element(kAXFocusedUIElementAttribute), field.isSettable(kAXSelectedTextRangeAttribute),
                  let count = field.text("AXNumberOfCharacters").flatMap(Int.init) ?? field.text(kAXValueAttribute)?.utf16.count else { return false }
            let all = NSRange(location: 0, length: count)
            return field.select(all) == .done && field.textSelection() == all
        }
        guard selected == true else { return nil }
        await input.show(.keys(KeyChipLabel.label(["cmd", "a"])), at: call.target?.resolved?.frame.map { CGPoint(x: $0.midX, y: $0.midY) })
        return ComputerReply.action("Selected all the text of the focused text view.", effect: "confirmed", evidence: ["selection_read_back"], ["path": .string("ax")])
    }

    // MARK: invoke_menu

    func invokeMenu(_ args: ComputerArguments) async throws -> JSONValue {
        guard let pid = args.pid, pid > 0 else { throw ComputerRefusal("invalid_arguments", "invoke_menu needs pid.", next: "list_windows") }
        let path = (args.strings("path") ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let problem = MenuPath.normalized(path) { throw ComputerRefusal("invalid_arguments", "invoke_menu: \(problem).") }
        guard ax.isTrusted else { throw ComputerRefusal("permission_required", ComputerPermissions.accessibilityMessage, next: "check_permissions") }
        let app = ax.application(pid: pid)
        let seconds = Self.actionSeconds + Double(path.count) * MenuPath.hopPause
        let lease = await keyFocus.protect(pid)
        defer { lease?.end() }
        let chosen = try await invokeMenuPath(path, app: app, seconds: seconds)
        return lease == nil && !keyFocus.isAvailable ? Self.flagged(chosen, "key_focus_guard", .string("unavailable")) : chosen
    }

    /// Marks a reply with a field, so the model sees the action ran without its protection: the user's typing may have been interrupted.
    private static func flagged(_ reply: JSONValue, _ key: String, _ value: JSONValue) -> JSONValue {
        guard case .object(var fields) = reply else { return reply }
        var data: [String: JSONValue] = [:]
        if case .object(let existing)? = fields["structuredContent"] { data = existing }
        data[key] = value
        fields["structuredContent"] = .object(data)
        return .object(fields)
    }

    private func invokeMenuPath(_ path: [String], app: any ComputerElement, seconds: Double) async throws -> JSONValue {
        // A lone top-level title would only leave its menu open, so the items it holds are listed instead and nothing is pressed.
        if path.count == 1, let items = try await bounded(seconds, { MenuPath.listing(app: app, menu: path[0]) }) ?? nil, !items.isEmpty {
            return ComputerReply.success("Menu \(path[0]) holds: \(items.joined(separator: ", ")). Nothing was pressed.", ["menu_items": .array(items.map { .string($0) }), "menu": .string(path[0])])
        }
        await showMenuPath(path, app: app, seconds: seconds)
        guard let result = try await bounded(seconds, { MenuPath.invoke(app: app, path: path) }) else { return Self.stalled("invoke_menu") }
        let full = path.joined(separator: " > ")
        switch result {
        case .invoked: return ComputerReply.action("Chose menu \(full).", effect: "unverifiable", ["path": .string("ax"), "menu_path": .array(path.map { .string($0) })])
        case .unavailable(let why): throw ComputerRefusal("menu_path_unavailable", "invoke_menu: \(why).")
        case .failed(let why, let closed):
            return ComputerReply.failure("invoke_menu \(full): \(why). The menus it opened were \(closed ? "closed" : "not confirmed closed"). It may have partly run.")
        }
    }

    /// The cursor goes to the menu title and then to the item, as a person's two clicks would, before the press that does it. An item whose frame the closed menu does not give
    /// (empty, or above its title) is skipped, and the title alone is shown.
    private func showMenuPath(_ path: [String], app: any ComputerElement, seconds: Double) async {
        guard let title = (try? await bounded(seconds) { MenuPath.frame(app: app, path: [path[0]]) }) ?? nil, title.width > 0, title.height > 0 else { return }
        await input.show(.menu, at: CGPoint(x: title.midX, y: title.midY))
        guard path.count > 1, let item = (try? await bounded(seconds) { MenuPath.frame(app: app, path: path) }) ?? nil, item.width > 0, item.height > 0, item.minY >= title.minY else { return }
        await input.show(.menu, at: CGPoint(x: item.midX, y: item.midY))
    }
}
