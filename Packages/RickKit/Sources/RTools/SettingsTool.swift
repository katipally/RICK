import Foundation
import FoundationModels
import RChat
import RHome

@Generable public enum SettingsAction: String, Sendable { case search, get, set, undo }

@Generable public struct SettingsArguments: Sendable {
    public var action: SettingsAction
    @Guide(description: "search: words about the setting; empty lists them. get and set: the key from search, such as proactive.quiet_hours") public var key: String?
    @Guide(description: "set: the new value, such as on, off, 15, a choice, comma separated items or a JSON object") public var value: String?
    @Guide(description: "undo: the id a change gave. Omit for the latest") public var id: String?
}

/// Rick's own settings, driven by `SettingsSchema`. A change that can be undone applies at once and keeps its old value for `undo`; one that governs safety or data leaving this Mac is not offered, and a risky one shows a card.
public struct SettingsTool: Tool, ReadOnlyCall {
    public let name = "settings"
    public let description = "Rick's own settings and switches, such as front context, voice, notifications, quiet hours, retention, always-allow approvals: search, get, set, undo. Only on the user's own request; a change can be undone with the id it gives. Never keys or secrets."
    static let listLimit = 12
    let gate: ToolGate
    let control: any SelfControlling
    let log: SelfUndoLog

    private struct Plan {
        let spec: SettingSpec
        let edit: SelfEdit<SettingValue>
    }

    public func isReadOnly(_ a: SettingsArguments) -> Bool { [.search, .get].contains(a.action) }

    public func call(arguments a: SettingsArguments) async throws -> String {
        let planned = Planned<Plan>()
        return try await gate.run(name, a.action.rawValue, Page.clip(a.key ?? "", 60), ask: { try await ask(a, planned) }) {
            switch a.action {
            case .search: return await search(a.key ?? "")
            case .get: return try await get(a.key)
            case .set: return try await set(planned.take())
            case .undo: return try await log.undo(a.id.nonEmpty)
            }
        }
    }

    private func ask(_ a: SettingsArguments, _ planned: Planned<Plan>) async throws -> Ask? {
        switch a.action {
        case .search, .get: return nil
        case .undo: return Ask("Undo \(a.id.nonEmpty ?? "the last change")", .reversibleWrite, workspace: true)
        case .set:
            let plan = planned.keep(try await plan(a))
            guard plan.edit.changes else { return nil }
            return plan.spec.confirms(plan.edit.new) ? Ask("Change \(plan.edit.line)\n\(plan.spec.doc)", .system, askEveryTime: true) : Ask("Set \(plan.edit.line)", .reversibleWrite, workspace: true)
        }
    }

    private func spec(_ key: String?) throws -> SettingSpec {
        guard let key = key.nonEmpty else { throw ChatError.invalidRequest("Give key. Find it with action search.") }
        guard !SettingsSchema.looksSecret(key) else { throw ChatError.invalidRequest("Keys, tokens and secrets are never available here. The person manages them in Settings.") }
        guard let spec = SettingsSchema.byKey[key] else { throw ChatError.invalidRequest("No setting is named \(key). Find it with action search.") }
        return spec
    }

    private func plan(_ a: SettingsArguments) async throws -> Plan {
        let spec = try spec(a.key)
        switch spec.gate {
        case .locked: throw ChatError.invalidRequest("\(spec.key) governs what Rick may do or where data goes, so only the person can change it, in Settings. Nothing was changed.")
        case .tool(let tool): throw ChatError.invalidRequest("\(spec.key) is changed with the \(tool) tool.")
        case .free, .confirmOn, .confirm: break
        }
        guard let text = a.value else { throw ChatError.invalidRequest("Give value.") }
        let value: SettingValue
        do { value = try spec.parse(text) } catch let problem as SettingProblem { throw ChatError.invalidRequest(problem.message) }
        guard let old = spec.read(from: await control.settings()) else { throw ChatError.invalidRequest("\(spec.key) cannot be changed here.") }
        let control = control
        return Plan(spec: spec, edit: SelfEdit(area: name, key: spec.key, old: old, new: value, show: { $0.display }, read: { spec.read(from: await control.settings()) }, write: { try await control.apply(spec, $0) }))
    }

    private func set(_ plan: Plan) async throws -> String {
        guard plan.edit.changes else { return "\(plan.spec.key) is already \(plan.edit.new.display)." }
        return try await plan.edit.apply(log: log, gate: gate)
    }

    private func get(_ key: String?) async throws -> String {
        let spec = try spec(key)
        let settings = await control.settings()
        if let current = spec.read(from: settings), let card = row(spec, current) { gate.attach(card, fallback: line(spec, settings)) }
        return line(spec, settings)
    }

    /// Whether a card may offer a control for this key: not one only the person may change, and not one another tool edits.
    static func controllable(_ spec: SettingSpec) -> Bool {
        switch spec.gate {
        case .locked, .tool: false
        case .free, .confirmOn, .confirm: !SettingsSchema.looksSecret(spec.key)
        }
    }

    /// What a toggle, a stepper or a pick shows for `value`: on is 1, a number is itself, a choice is its place in the list. Nil for a shape that has no control.
    static func controlValue(_ spec: SettingSpec, _ value: SettingValue) -> Double? {
        switch (spec.kind, value) {
        case (.bool, .bool(let on)): on ? 1 : 0
        case (.int, .int(let number)): Double(number)
        case (.choice(let options), .text(let current)): options.firstIndex(of: current).map(Double.init)
        default: nil
        }
    }

    /// A toggle, a stepper or a pick that runs `set` for this key, so a tap changes it through the same gate. A key only the person may change, or a shape that has no control, gets none.
    /// It is bound to the setting itself, so the card shows what the setting is now and not what it was when the card was made.
    private func row(_ spec: SettingSpec, _ value: SettingValue) -> WidgetTree? {
        guard Self.controllable(spec) else { return nil }
        var control: WidgetNode
        switch (spec.kind, value) {
        case (.bool, .bool):
            control = WidgetNode(.button)
            control.mode = .toggle
        case (.int(let range), .int):
            control = WidgetNode(.slider)
            (control.mode, control.min, control.max) = (.stepper, Double(range.lowerBound), Double(range.upperBound))
            control.step = Double(max(1, (range.count + WidgetLimits.stepTicks - 1) / WidgetLimits.stepTicks))
        case (.choice(let options), .text):
            control = WidgetNode(.choice)
            control.items = options.map { WidgetNode.Item(title: $0) }
            control.mode = options.count <= WidgetLimits.segmentItems && options.allSatisfy { $0.count <= WidgetLimits.segmentChars } ? .segments : nil
        default: return nil
        }
        control.value = Self.controlValue(spec, value)
        control.source = WidgetSource(.setting, target: spec.key)
        control.text = String(spec.key.map { $0 == "_" || $0 == "." ? " " : $0 }.prefix(WidgetLimits.titleChars))
        if control.type == .button { control.action = spec.key } else { control.name = spec.key }
        control.run = WidgetAction(tool: name, args: ["action": "set", "key": .text(spec.key), "value": .text(WidgetAction.valueToken)])
        var note = WidgetNode(.text, text: Page.clip(spec.doc, 200))
        note.style = .caption
        return try? WidgetTree(root: WidgetNode(.col, children: [control, note]))
    }

    private func search(_ query: String) async -> String {
        let found = SettingsSchema.search(query)
        guard !found.isEmpty else { return "No setting matches. Try other words, or an empty search." }
        let settings = await control.settings()
        let shown = found.prefix(Self.listLimit).map { line($0, settings) }
        if let only = found.first, found.count == 1, let current = only.read(from: settings), let card = row(only, current) { gate.attach(card, fallback: shown[0]) }
        else { gate.showList("Settings", found.prefix(Self.listLimit).map { WidgetNode.Item(title: $0.key, detail: $0.read(from: settings)?.display) }) }
        return shown.joined(separator: "\n") + (found.count > Self.listLimit ? "\n(+\(found.count - Self.listLimit) more: use more specific words)" : "")
    }

    /// `key = value  [who may change it]  what it does`.
    private func line(_ spec: SettingSpec, _ settings: RickSettings) -> String {
        let note: String = switch spec.gate {
        case .free: ""
        case .confirmOn: " [asks to turn on]"
        case .confirm: " [asks]"
        case .locked: " [Settings only]"
        case .tool(let tool): " [use \(tool)]"
        }
        return Page.clip("\(spec.key) = \(spec.read(from: settings)?.display ?? "(unset)")\(note)  \(spec.doc)", 300)
    }
}
