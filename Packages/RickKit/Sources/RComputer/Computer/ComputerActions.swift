import AppKit
import ApplicationServices
import Foundation
import RChat

extension RickComputerDriver {
    /// Seconds one accessibility action may take, over the per-call messaging timeout of the elements it touches.
    private static let actionSeconds = 8.0

    private static func stalled(_ what: String) -> JSONValue {
        ComputerReply.failure("\(what) did not finish: an accessibility call stopped answering. It may have partly run; read the window again before repeating.")
    }

    private static func unreachable(_ pid: pid_t?) -> ComputerRefusal {
        ComputerRefusal("ax_unreachable", "The app (pid \(pid ?? 0)) did not answer accessibility, so nothing was sent. Check that Accessibility is allowed and the app is responding.", next: "check_permissions")
    }

    /// Shows Rick's cursor on the element an accessibility act is about to touch, inside its window; nothing when its place is unknown.
    private func showAction(_ frame: CGRect?, _ call: ComputerInputRequest) async {
        guard let frame, frame.width > 0, frame.height > 0 else { return }
        await input.showAction(at: CGPoint(x: frame.midX, y: frame.midY), width: min(frame.width, frame.height), window: call.target?.windowID)
    }

    // MARK: click

    /// An element token is pressed through accessibility; anything else, an element nothing can press, and every call that asks for the foreground, goes to the pointer route.
    func click(_ args: ComputerArguments) async throws -> JSONValue {
        let call = try request("click", args)
        guard let hit = call.target?.resolved, args.string("delivery_mode") != "foreground" else { return try await input.click(call) }
        let element = hit.element
        // Pressing a popup button opens its menu, which steals key focus from the user's app in the same way a menu path does.
        let lease: KeyFocusLease? = if let pid = call.target?.pid { await keyFocus.protect(pid) } else { nil }
        defer { lease?.end() }
        let watch = call.target.map { FrontWatch(target: $0.pid) }
        await showAction(hit.frame, call)
        guard let result = try await bounded(Self.actionSeconds, { ElementActions.click(element) }) else { return Self.stalled("click") }
        let moved = await watch?.finish() == true
        if result.disabled {
            return ComputerReply.refusal("element_disabled", "\"\(result.label)\" is disabled, so nothing was clicked.")
        }
        switch result.press {
        case .done(let route, let effect)?:
            return Self.moved(moved, ComputerReply.action("Clicked \"\(result.label)\" [\(hit.token)].", effect: effect, evidence: effect == "confirmed" ? ["value_changed"] : [], ["path": .string(route)]))
        case .failed(let failure)?:
            if failure == .unreachable { throw Self.unreachable(call.target?.pid) }
            return ComputerReply.failure("Clicking \"\(result.label)\" failed with accessibility error \(failure). It may have partly run.")
        default:
            return try await input.click(call)
        }
    }

    // MARK: set_value

    func setValue(_ args: ComputerArguments) async throws -> JSONValue {
        guard args.string("element_token") != nil, let value = args.string("value") else {
            throw ComputerRefusal("invalid_arguments", "set_value needs element_token and value.", next: "get_window_state")
        }
        let call = try request("set_value", args)
        guard let hit = call.target?.resolved else { throw ComputerRefusal("invalid_arguments", "set_value needs an element_token from get_window_state.", next: "get_window_state") }
        let element = hit.element
        let watch = call.target.map { FrontWatch(target: $0.pid) }
        await showAction(hit.frame, call)
        guard let result = try await bounded(Self.actionSeconds, { ElementValues.set(value, on: element) }) else { return Self.stalled("set_value") }
        let moved = await watch?.finish() == true
        switch result {
        case .written(let verified):
            return Self.moved(moved, ComputerReply.action("Set [\(hit.token)] to \"\(value)\".", effect: verified ? "confirmed" : "unverifiable", evidence: verified ? ["value_read_back"] : [], ["path": .string("ax"), "verified": .bool(verified)]))
        case .refused(let why):
            throw ComputerRefusal("set_value_unavailable", why)
        case .failed(let failure):
            if failure == .unreachable { throw Self.unreachable(call.target?.pid) }
            return ComputerReply.failure("Setting [\(hit.token)] failed with accessibility error \(failure). It may have partly run.")
        }
    }

    // MARK: type_text

    /// Text goes in as one `AXSelectedText` write on the token's element or, without a token, the app's focused one. A pixel target, a terminal, a call that asks
    /// for the foreground, a field that drops the write and an element that takes none go to the input route, which types per character.
    func typeText(_ args: ComputerArguments) async throws -> JSONValue {
        guard let text = args.string("text"), !text.isEmpty else { throw ComputerRefusal("invalid_arguments", "type_text needs non-empty text.") }
        let call = try request("type_text", args)
        guard let pid = call.target?.pid else { throw ComputerRefusal("invalid_arguments", "type_text needs a pid or an element_token.", next: "get_window_state") }
        let pixelTarget = call.target?.resolved == nil && args.double("x") != nil
        let terminal = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map(TextInput.isTerminal) ?? false
        guard !pixelTarget, !terminal, args.string("delivery_mode") != "foreground" else { return try await input.typeText(call) }

        let resolved = call.target?.resolved?.element, ax = self.ax
        let watch = FrontWatch(target: pid)
        await showAction(call.target?.resolved?.frame, call)
        let outcome = try await bounded(Self.actionSeconds) { () -> TextInsertion in
            guard let element = resolved ?? ax.application(pid: pid).element(kAXFocusedUIElementAttribute) else { return .noElement }
            return TextInput.insert(text, into: element)
        }
        let moved = await watch.finish()
        switch outcome {
        case nil: return Self.stalled("type_text")
        case .noElement?, .unsupported?, .unchanged?: return try await input.typeText(call)
        case .unreachable?: throw Self.unreachable(pid)
        case .inserted(let effect)?:
            return Self.moved(moved, ComputerReply.action("Typed \(text.count) character(s).", effect: effect, evidence: effect == "confirmed" ? ["value_changed"] : [], ["path": .string("ax"), "characters": .int(text.count)]))
        }
    }

    // MARK: scroll to element

    /// A scroll that names an element the window has scrolled away asks the element to scroll itself into view, which is exact where wheel notches are a guess.
    /// Nil when it was not asked for or the element cannot, so the wheel goes out as usual.
    func revealElement(_ args: ComputerArguments) async throws -> JSONValue? {
        guard args.bool("reveal") == true, let hit = try request("scroll", args).target?.resolved else { return nil }
        let element = hit.element
        let outcome = try await bounded(Self.actionSeconds) { element.actions().contains("AXScrollToVisible") ? element.perform("AXScrollToVisible") : .unsupported }
        guard outcome == .done else { return nil }
        return ComputerReply.action("Scrolled [\(hit.token)] into view.", effect: "unverifiable", ["path": .string("ax")])
    }

    // MARK: select all

    /// Command-A in a text view is made as a selection of its whole range, read back, which needs neither the keyboard nor the front: a background chord often lands
    /// nowhere visible. Nil when the focus is not a text view that takes it, or the real keyboard was asked for, so the keys go out as usual.
    func selectAllText(_ args: ComputerArguments) async throws -> JSONValue? {
        let chord = Set((args.strings("keys") ?? []).map { $0.lowercased() == "command" ? "cmd" : $0.lowercased() })
        guard chord == ["cmd", "a"], args.string("delivery_mode") != "foreground" else { return nil }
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
        if args.string("delivery_mode") == "foreground" { return try await chooseMenuByClicks(path, pid: pid, app: app, args, seconds: seconds) }
        let lease = await keyFocus.protect(pid)
        defer { lease?.end() }
        let watch = FrontWatch(target: pid)
        let chosen = try await invokeMenuInBackground(path, app: app, seconds: seconds)
        let reply = Self.moved(await watch.finish(), chosen)
        return lease == nil && !keyFocus.isAvailable ? Self.flagged(reply, "key_focus_guard", .string("unavailable")) : reply
    }

    /// Marks a reply whose accessibility act brought the app forward and was undone, so the caller can drop that route for the app.
    private static func moved(_ moved: Bool, _ reply: JSONValue) -> JSONValue { moved ? flagged(reply, "focus_changed", .bool(true)) : reply }

    /// Marks a reply with a field, so the model sees the action ran without its protection: the user's typing may have been interrupted.
    private static func flagged(_ reply: JSONValue, _ key: String, _ value: JSONValue) -> JSONValue {
        guard case .object(var fields) = reply else { return reply }
        var data: [String: JSONValue] = [:]
        if case .object(let existing)? = fields["structuredContent"] { data = existing }
        data[key] = value
        fields["structuredContent"] = .object(data)
        return .object(fields)
    }

    private func invokeMenuInBackground(_ path: [String], app: any ComputerElement, seconds: Double) async throws -> JSONValue {
        // A lone top-level title would only leave its menu open, so the items it holds are listed instead and nothing is pressed.
        if path.count == 1, let items = try await bounded(seconds, { MenuPath.listing(app: app, menu: path[0]) }) ?? nil, !items.isEmpty {
            return ComputerReply.success("Menu \(path[0]) holds: \(items.joined(separator: ", ")). Nothing was pressed.", ["menu_items": .array(items.map { .string($0) }), "menu": .string(path[0])])
        }
        guard let result = try await bounded(seconds, { MenuPath.invoke(app: app, path: path) }) else { return Self.stalled("invoke_menu") }
        let full = path.joined(separator: " > ")
        switch result {
        case .invoked: return ComputerReply.action("Chose menu \(full).", effect: "unverifiable", ["path": .string("ax"), "menu_path": .array(path.map { .string($0) })])
        case .unavailable(let why): throw ComputerRefusal("menu_path_unavailable", "invoke_menu: \(why).")
        case .failed(let why, let closed):
            return ComputerReply.failure("invoke_menu \(full): \(why). The menus it opened were \(closed ? "closed" : "not confirmed closed"). It may have partly run.")
        }
    }

    /// The menu chosen as a person does, with the app in front: a real click on each title and then on the item, each found in the live menu bar and aimed at by its
    /// accessibility frame. A click that is refused ends it, and the menus it opened are closed.
    private func chooseMenuByClicks(_ path: [String], pid: pid_t, app: any ComputerElement, _ args: ComputerArguments, seconds: Double) async throws -> JSONValue {
        let full = path.joined(separator: " > ")
        for depth in path.indices {
            let prefix = Array(path[...depth])
            guard let frame = try await bounded(seconds, { MenuPath.frame(app: app, path: prefix) }) ?? nil else {
                _ = try? await bounded(seconds) { MenuPath.dismiss(app, top: path[0]) }
                throw ComputerRefusal("menu_path_unavailable", "invoke_menu: \"\(prefix.joined(separator: " > "))\" is missing, ambiguous or disabled.")
            }
            var click: [String: JSONValue] = ["pid": .int(Int(pid)), "session": .string(args.session), "delivery_mode": .string("foreground"),
                                              "screen_x": .number(frame.midX), "screen_y": .number(frame.midY), "screen_width": .number(min(frame.width, frame.height))]
            if let window = args.int("window_id") { click["window_id"] = .int(window) }
            let reply: JSONValue
            do {
                reply = try await input.click(ComputerInputRequest(tool: "click", arguments: ComputerArguments(click), session: args.session,
                                                                   target: ComputerInputTarget(pid: pid, windowID: args.int("window_id"), resolved: nil, capture: nil)))
            } catch {
                _ = try? await bounded(seconds) { MenuPath.dismiss(app, top: path[0]) }
                throw error
            }
            guard reply["isError"] != .bool(true) else {
                _ = try? await bounded(seconds) { MenuPath.dismiss(app, top: path[0]) }
                return reply
            }
            if depth + 1 < path.count { try await Task.sleep(for: .seconds(MenuPath.hopPause)) }
        }
        return ComputerReply.action("Chose menu \(full) with real clicks.", effect: "unverifiable", route: "cgevent", delivery: "foreground", ["path": .string("cgevent"), "menu_path": .array(path.map { .string($0) })])
    }
}
