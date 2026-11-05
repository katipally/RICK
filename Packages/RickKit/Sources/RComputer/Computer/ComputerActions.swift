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

    // MARK: click

    /// An element token is pressed through accessibility; anything else, and an element nothing can press, goes to the pointer route.
    func click(_ args: ComputerArguments) async throws -> JSONValue {
        let call = try request("click", args)
        guard let hit = call.target?.resolved else { return try await input.click(call) }
        let element = hit.element
        guard let result = try await bounded(Self.actionSeconds, { ElementActions.click(element) }) else { return Self.stalled("click") }
        if result.disabled {
            return ComputerReply.refusal("element_disabled", "\"\(result.label)\" is disabled, so nothing was clicked.")
        }
        switch result.press {
        case .done(let route, let effect)?:
            return ComputerReply.action("Clicked \"\(result.label)\" [\(hit.token)].", effect: effect, evidence: effect == "confirmed" ? ["value_changed"] : [], ["path": .string(route)])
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
        guard let result = try await bounded(Self.actionSeconds, { ElementValues.set(value, on: element) }) else { return Self.stalled("set_value") }
        switch result {
        case .written(let verified):
            return ComputerReply.action("Set [\(hit.token)] to \"\(value)\".", effect: verified ? "confirmed" : "unverifiable", evidence: verified ? ["value_read_back"] : [], ["path": .string("ax"), "verified": .bool(verified)])
        case .refused(let why):
            throw ComputerRefusal("set_value_unavailable", why)
        case .failed(let failure):
            if failure == .unreachable { throw Self.unreachable(call.target?.pid) }
            return ComputerReply.failure("Setting [\(hit.token)] failed with accessibility error \(failure). It may have partly run.")
        }
    }

    // MARK: type_text

    /// Text goes in as one `AXSelectedText` write on the token's element or, without a token, the app's focused one. A pixel target, a terminal,
    /// a field that drops the write and an element that takes none go to the input route, which types per character.
    func typeText(_ args: ComputerArguments) async throws -> JSONValue {
        guard let text = args.string("text"), !text.isEmpty else { throw ComputerRefusal("invalid_arguments", "type_text needs non-empty text.") }
        let call = try request("type_text", args)
        guard let pid = call.target?.pid else { throw ComputerRefusal("invalid_arguments", "type_text needs a pid or an element_token.", next: "get_window_state") }
        let pixelTarget = call.target?.resolved == nil && args.double("x") != nil
        let terminal = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map { TextInput.terminalBundles.contains($0) } ?? false
        guard !pixelTarget, !terminal else { return try await input.typeText(call) }

        let resolved = call.target?.resolved?.element, ax = self.ax
        let outcome = try await bounded(Self.actionSeconds) { () -> TextInsertion in
            guard let element = resolved ?? ax.application(pid: pid).element(kAXFocusedUIElementAttribute) else { return .noElement }
            return TextInput.insert(text, into: element)
        }
        switch outcome {
        case nil: return Self.stalled("type_text")
        case .noElement?, .unsupported?, .unchanged?: return try await input.typeText(call)
        case .unreachable?: throw Self.unreachable(pid)
        case .inserted(let effect)?:
            return ComputerReply.action("Typed \(text.count) character(s).", effect: effect, evidence: effect == "confirmed" ? ["value_changed"] : [], ["path": .string("ax"), "characters": .int(text.count)])
        }
    }

    // MARK: invoke_menu

    func invokeMenu(_ args: ComputerArguments) async throws -> JSONValue {
        guard let pid = args.pid, pid > 0 else { throw ComputerRefusal("invalid_arguments", "invoke_menu needs pid.", next: "list_windows") }
        let path = (args.strings("path") ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let problem = MenuPath.normalized(path) { throw ComputerRefusal("invalid_arguments", "invoke_menu: \(problem).") }
        guard ax.isTrusted else { throw ComputerRefusal("permission_required", ComputerPermissions.accessibilityMessage, next: "check_permissions") }
        let app = ax.application(pid: pid)
        let lease = await keyFocus.protect(pid)
        defer { lease?.end() }
        let seconds = Self.actionSeconds + Double(path.count) * MenuPath.hopPause
        guard let result = try await bounded(seconds, { MenuPath.invoke(app: app, path: path) }) else { return Self.stalled("invoke_menu") }
        let full = path.joined(separator: " > ")
        switch result {
        case .invoked: return ComputerReply.action("Chose menu \(full).", effect: "unverifiable", ["path": .string("ax"), "menu_path": .array(path.map { .string($0) })])
        case .unavailable(let why): throw ComputerRefusal("menu_path_unavailable", "invoke_menu: \(why).")
        case .failed(let why, let closed):
            return ComputerReply.failure("invoke_menu \(full): \(why). The menus it opened were \(closed ? "closed" : "not confirmed closed"). It may have partly run.")
        }
    }
}
