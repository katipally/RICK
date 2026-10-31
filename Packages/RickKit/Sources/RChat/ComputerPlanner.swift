import ApplicationServices
import Foundation

struct SoftFailure: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Verdict: Sendable, Equatable {
    let ok: Bool
    let text: String
}

/// What an action did, and how to check whether it had the expected effect.
struct Attempt: Sendable {
    var failure: String?
    var check: @Sendable () -> Verdict = { Verdict(ok: true, text: "") }
}

/// One action, fully resolved and ready to run once the user allows it. Planning only reads.
struct ActionPlan: Sendable {
    var summary: String
    var destructiveTarget: String?
    var detail = ""
    var targets: [any UIElementRef] = []
    var run: @Sendable () -> Attempt
}

/// Turns a `computer` request into an `ActionPlan` against an accessibility backend. Synchronous and
/// bounded: the session runs it off the main actor.
enum ComputerPlanner {
    static func describe(_ node: UINode) -> String {
        let name = node.label.isEmpty ? "" : " “\(node.label.brief(60))”"
        return String(node.role.dropFirst(2)).lowercased() + name
    }

    static func plan(_ operation: ComputerUseSession.Operation, _ args: ComputerArguments, app: RunningApp,
                     backend: any ComputerBackend, settle: Double) throws -> ActionPlan {
        let root = backend.root(pid: app.pid)
        @Sendable func resolve() throws -> ElementResolver.Resolved {
            var budget = WalkBudget(seconds: 1)
            do { return try ElementResolver.resolve(args.ref, root: root, budget: &budget) }
            catch { throw SoftFailure(error.localizedDescription) }
        }
        @Sendable func digest() -> AppDigest { DigestReader.read(root: root, focused: backend.focused(pid: app.pid)) }
        /// Waits for the first sign of change; reports none if the app stays quiet for `settle` seconds.
        @Sendable func observed(_ before: AppDigest, extra: () -> [String] = { [] }) -> Verdict {
            let end = ContinuousClock.now + .milliseconds(Int(settle * 1000))
            var found: [String] = []
            repeat {
                found = extra() + before.changes(to: digest())
                if !found.isEmpty { break }
                Thread.sleep(forTimeInterval: 0.1)
            } while ContinuousClock.now < end
            return found.isEmpty ? Verdict(ok: false, text: "no observable change in \(app.name)")
                : Verdict(ok: true, text: found.joined(separator: "; "))
        }
        @Sendable func targetChanges(_ before: UINode) -> [String] {
            var budget = WalkBudget(seconds: 0.4, maxNodes: 200)
            guard let now = try? ElementResolver.resolve(args.ref, root: root, budget: &budget).node else { return ["the control is gone, so the UI changed"] }
            var changes: [String] = []
            if now.value != before.value { changes.append("value is now “\(now.value.brief(60))”") }
            if now.title != before.title { changes.append("title is now “\(now.title.brief(60))”") }
            if now.enabled != before.enabled { changes.append(now.enabled ? "now enabled" : "now disabled") }
            if now.focused != before.focused && now.focused { changes.append("now focused") }
            return changes
        }
        func text(max: Int = 2000) throws -> String {
            guard !args.text.isEmpty, args.text.count <= max else { throw SoftFailure("Provide text up to \(max) characters.") }
            return args.text
        }

        switch operation {
        case .press:
            let target = try resolve()
            let node = target.node
            guard node.enabled else { throw SoftFailure("\(describe(node)) is disabled.") }
            // A button without a title often carries its caption in a child, or only in its identifier.
            let captions = target.element.children().prefix(8).map { $0.node() }.flatMap { [$0.title, $0.desc, $0.value] }
            let destructive = ComputerSafety.isDestructive([node.title, node.desc, node.identifier] + captions)
            return ActionPlan(summary: "press \(describe(node))", destructiveTarget: destructive ? describe(node) : nil, targets: [target.element]) {
                guard let live = try? resolve(), live.element.isSame(as: target.element), live.node.enabled else { return Attempt(failure: "The control changed. Run find again.") }
                let before = digest()
                let names = live.element.actions()
                guard let action = [kAXPressAction, "AXPick", kAXConfirmAction].first(where: names.contains) else {
                    return Attempt(failure: "\(describe(node)) has no press action (it offers: \(names.map { $0.dropFirst(2) }.joined(separator: ", "))). Try focus, setValue or menu.")
                }
                guard live.element.perform(action) else { return Attempt(failure: "The app refused the press. It may be busy or covered by a dialog.") }
                return Attempt(failure: nil) { observed(before) { targetChanges(node) } }
            }

        case .setValue, .type:
            let content = try text()
            let target = args.ref.isEmpty ? nil : try resolve()
            if operation == .setValue, target == nil { throw SoftFailure("setValue needs a ref from find.") }
            let focusNode = target?.node ?? backend.focused(pid: app.pid)?.node()
            guard let focusNode else { throw SoftFailure("Nothing is focused. Pass the ref of a text field from find.") }
            guard !focusNode.isSecure else { throw SoftFailure("Rick never types into secure fields. Ask the user to enter it themselves.") }
            let password = ComputerSafety.isPasswordLike(focusNode)
            let shell = ComputerSafety.isShellInput(bundleID: app.bundleID, node: focusNode)
            let textual = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(focusNode.role)
            // Setting a checkbox or switch is a press by another name.
            let switches = !textual && ComputerSafety.isDestructive([focusNode.title, focusNode.desc, focusNode.identifier])
            let verb = operation == .setValue ? "replace text in" : "type into"
            let risk: String? = password ? "\(describe(focusNode)) (\(content.count) characters)" : (shell || switches ? describe(focusNode) : nil)
            let detail = password ? "" : (shell ? "Typing into a terminal can run commands, and a new line runs them. Exact text:\n\(content)" : "Text: \(content.brief(300))")
            let planned = target == nil ? backend.focused(pid: app.pid) : nil
            let fieldIdentity = target?.element ?? planned
            return ActionPlan(summary: "\(verb) \(describe(focusNode))", destructiveTarget: risk, detail: detail, targets: fieldIdentity.map { [$0] } ?? []) {
                let before = digest()
                if operation == .setValue {
                    guard let live = try? resolve(), let fieldIdentity, live.element.isSame(as: fieldIdentity) else { return Attempt(failure: "The field changed. Run find again.") }
                    guard !live.node.isSecure, live.element.set(kAXValueAttribute, .text(content)) else {
                        return Attempt(failure: "The app rejected the new value (read-only field?). Try focus then type.")
                    }
                    return Attempt(failure: nil) {
                        let end = ContinuousClock.now + .milliseconds(Int(settle * 1000))
                        var value = ""
                        repeat {
                            var budget = WalkBudget(seconds: 0.4, maxNodes: 200)
                            value = (try? ElementResolver.resolve(args.ref, root: root, budget: &budget).node.value) ?? ""
                            if value == content { return Verdict(ok: true, text: "value is now “\(content.brief(60))”") }
                            Thread.sleep(forTimeInterval: 0.1)
                        } while ContinuousClock.now < end
                        return Verdict(ok: false, text: "value is “\(value.brief(60))”, not the requested text")
                    }
                }
                if let target, !target.element.set(kAXFocusedAttribute, .flag(true)) {
                    return Attempt(failure: "The field would not take focus. Try press on it first.")
                }
                guard let focused = backend.focused(pid: app.pid), !focused.node().isSecure else {
                    return Attempt(failure: "Rick never types into secure fields. Ask the user to enter it themselves.")
                }
                if let target, !focused.isSame(as: target.element) { return Attempt(failure: "The intended field did not receive focus. No text was typed.") }
                if let planned, !focused.isSame(as: planned) { return Attempt(failure: "Focus moved before the text was typed. Check the focused field, then try again.") }
                let oldValue = focused.node().value
                do { try backend.type(content, to: app.pid) } catch { return Attempt(failure: error.localizedDescription) }
                return Attempt(failure: nil) {
                    let end = ContinuousClock.now + .milliseconds(Int(settle * 1000))
                    repeat {
                        let value = backend.focused(pid: app.pid)?.node().value ?? ""
                        if value != oldValue, value.contains(content) { return Verdict(ok: true, text: "the field now contains the text") }
                        Thread.sleep(forTimeInterval: 0.1)
                    } while ContinuousClock.now < end
                    let fallback = observed(before)
                    return fallback.ok ? fallback : Verdict(ok: false, text: "the text did not appear in the focused field")
                }
            }

        case .focus:
            let target = try resolve()
            return ActionPlan(summary: "focus \(describe(target.node))", targets: [target.element]) {
                guard let live = try? resolve(), live.element.isSame(as: target.element), live.element.set(kAXFocusedAttribute, .flag(true)) else {
                    return Attempt(failure: "The element would not take focus.")
                }
                return Attempt(failure: nil) {
                    let end = ContinuousClock.now + .milliseconds(Int(settle * 1000))
                    repeat {
                        if let focused = backend.focused(pid: app.pid), focused.isSame(as: live.element) { return Verdict(ok: true, text: "focus is on it") }
                        Thread.sleep(forTimeInterval: 0.1)
                    } while ContinuousClock.now < end
                    return Verdict(ok: false, text: "focus did not move to it")
                }
            }

        case .scroll:
            let target = try resolve()
            let direction = args.query.folded
            let attribute: String
            let sign: Double
            switch direction {
            case "down": (attribute, sign) = (kAXVerticalScrollBarAttribute, 1)
            case "up": (attribute, sign) = (kAXVerticalScrollBarAttribute, -1)
            case "right": (attribute, sign) = (kAXHorizontalScrollBarAttribute, 1)
            case "left": (attribute, sign) = (kAXHorizontalScrollBarAttribute, -1)
            default: throw SoftFailure("Set query to up, down, left or right.")
            }
            let pages = Double(min(max(args.offset, 1), 10))
            return ActionPlan(summary: "scroll \(direction) in \(describe(target.node))", targets: [target.element]) {
                // The ref may point inside the scroll area, so the nearest enclosing bar wins.
                guard let live = try? resolve(), live.element.isSame(as: target.element) else {
                    return Attempt(failure: "The scroll target changed. Run find again.")
                }
                let chain = ElementResolver.chain(root, live.ref.path)
                guard let bar = chain.reversed().lazy.compactMap({ $0.related(attribute) }).first, let start = bar.number(kAXValueAttribute) else {
                    return Attempt(failure: "No scroll bar found for that element. Use computer_use for wheel scrolling.")
                }
                let end = min(max(start + sign * pages * 0.25, 0), 1)
                guard end != start else { return Attempt(failure: "Already at the \(direction == "down" || direction == "right" ? "end" : "start").") }
                guard bar.set(kAXValueAttribute, .number(end)) else { return Attempt(failure: "The scroll bar would not move.") }
                return Attempt(failure: nil) {
                    let now = bar.number(kAXValueAttribute) ?? start
                    return now != start ? Verdict(ok: true, text: "scrolled to \(Int(now * 100))%") : Verdict(ok: false, text: "scroll position did not change")
                }
            }

        case .menu:
            let path = MenuPath.parse(args.query)
            guard !path.isEmpty else { throw SoftFailure("Set query to a menu path such as File > Export…") }
            guard let bar = root.related(kAXMenuBarAttribute) else { throw SoftFailure("\(app.name) exposes no menu bar. Try key or computer_use.") }
            switch MenuPath.select(path, menuBar: bar) {
            case .missing(let level, let available):
                throw SoftFailure("No menu item matches in \(level). Available: \(available.prefix(14).joined(separator: ", ")).")
            case .found(let plannedItem, let node, let resolved):
                guard node.enabled else { throw SoftFailure("Menu item \(resolved.joined(separator: " > ")) is disabled.") }
                let full = resolved.joined(separator: " > ")
                return ActionPlan(summary: "choose menu \(full)", destructiveTarget: ComputerSafety.isDestructive(resolved.joined(separator: " ")) ? "menu \(full)" : nil, targets: [plannedItem]) {
                    // Menus can rebuild when other windows change, so select again at run time.
                    guard let menuBar = root.related(kAXMenuBarAttribute), case .found(let item, let currentNode, let again) = MenuPath.select(path, menuBar: menuBar), again == resolved,
                          item.isSame(as: plannedItem), currentNode.enabled else {
                        return Attempt(failure: "The menu changed. Try menu again.")
                    }
                    let before = digest()
                    guard item.perform(kAXPressAction) else { return Attempt(failure: "The app refused that menu item.") }
                    return Attempt(failure: nil) { observed(before) }
                }
            }

        case .key:
            let chord = args.query
            let key: DesktopKey
            do { key = try DesktopKey.parse(chord) } catch { throw SoftFailure(error.localizedDescription) }
            let plannedFocus = backend.focused(pid: app.pid)
            let focus = plannedFocus?.node()
            if focus?.isSecure == true { throw SoftFailure("Rick never types into secure fields. Ask the user to enter it themselves.") }
            // Return and Space press the focused control, or the dialog's default button.
            var armed: [String] = []
            if ComputerSafety.activatesFocus(chord) {
                let defaultButton = root.related(kAXFocusedWindowAttribute)?.related("AXDefaultButton")?.node()
                armed = [focus, defaultButton].compactMap { $0 }.flatMap { [$0.title, $0.desc, $0.identifier] }
            }
            let shell = ComputerSafety.isShellInput(bundleID: app.bundleID, node: focus)
            let risky = ComputerSafety.isDestructiveChord(chord) || ComputerSafety.isDestructive(armed)
            return ActionPlan(summary: "send shortcut \(chord.uppercased())", destructiveTarget: risky || shell ? "shortcut \(chord.uppercased())" : nil,
                              detail: shell ? "Keys sent to a terminal can run commands. Return runs the current line." : "", targets: plannedFocus.map { [$0] } ?? []) {
                if let plannedFocus {
                    guard let current = backend.focused(pid: app.pid), current.isSame(as: plannedFocus) else {
                        return Attempt(failure: "Focus changed before the shortcut. Observe again.")
                    }
                } else if backend.focused(pid: app.pid) != nil {
                    return Attempt(failure: "Focus changed before the shortcut. Observe again.")
                }
                guard backend.focused(pid: app.pid)?.node().isSecure != true else {
                    return Attempt(failure: "Rick never types into secure fields. Ask the user to enter it themselves.")
                }
                let before = digest()
                do { try backend.send(key: key, to: app.pid) } catch { return Attempt(failure: error.localizedDescription) }
                return Attempt(failure: nil) { observed(before) }
            }

        case .raise, .close:
            let target = try resolve()
            guard target.node.role == kAXWindowRole || target.node.role == kAXSheetRole else {
                throw SoftFailure("\(operation == .raise ? "raise" : "close") needs a window ref from windows.")
            }
            let title = target.node.title
            let closing = operation == .close
            return ActionPlan(summary: "\(closing ? "close" : "raise") window “\(title.brief(60))”", targets: [target.element]) {
                guard let live = try? resolve(), live.element.isSame(as: target.element) else { return Attempt(failure: "The window changed. Run windows again.") }
                let before = digest()
                if closing {
                    guard let button = live.element.related(kAXCloseButtonAttribute), button.perform(kAXPressAction) else {
                        return Attempt(failure: "This window has no close button.")
                    }
                    return Attempt(failure: nil) {
                        let end = ContinuousClock.now + .milliseconds(Int(settle * 1000))
                        repeat {
                            let after = digest()
                            if after.windows.filter({ $0 == title }).count < before.windows.filter({ $0 == title }).count { return Verdict(ok: true, text: "window closed") }
                            if let sheet = after.windows.first(where: { !before.windows.contains($0) }) { return Verdict(ok: true, text: "a dialog appeared: “\(sheet.brief(40))”, answer it to finish closing") }
                            Thread.sleep(forTimeInterval: 0.1)
                        } while ContinuousClock.now < end
                        return Verdict(ok: false, text: "the window is still open")
                    }
                }
                _ = root.set(kAXFrontmostAttribute, .flag(true))
                guard live.element.perform(kAXRaiseAction) else { return Attempt(failure: "The app refused to raise the window.") }
                return Attempt(failure: nil) {
                    let end = ContinuousClock.now + .milliseconds(Int(settle * 1000))
                    repeat {
                        if digest().front == title { return Verdict(ok: true, text: "window is in front") }
                        Thread.sleep(forTimeInterval: 0.1)
                    } while ContinuousClock.now < end
                    return Verdict(ok: false, text: "another window is still in front")
                }
            }

        case .apps, .windows, .find, .inspect, .selection, .open:
            throw SoftFailure("Not an action.")
        }
    }
}
