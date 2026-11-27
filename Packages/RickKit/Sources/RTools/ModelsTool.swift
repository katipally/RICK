import Foundation
import FoundationModels
import RChat
import RHome
import RToolsCore

@Generable public enum ModelsAction: String, Sendable { case show, set, effort, undo }

@Generable public struct ModelsArguments: Sendable {
    public var action: ModelsAction
    @Guide(description: "set: the one model Rick uses: apple, pcc, or a provider with its model such as anthropic:claude-sonnet-5-5") public var entry: String?
    @Guide(description: "effort: a provider name from show") public var provider: String?
    @Guide(description: "effort: default, off, low, medium or high") public var value: String?
    @Guide(description: "undo: the id a change gave. Omit for the latest") public var id: String?
}

/// Which AI model Rick uses. The selection decides where the person's words travel, so changing it shows a card; the thinking level only changes effort, so it applies at once. Keys never appear here.
public struct ModelsTool: Tool, ReadOnlyCall {
    public let name = "models"
    public let description = "Which AI model Rick uses: show the selected model, providers and thinking level; set the one model or the thinking effort; undo. Only on the user's own request. Never keys."
    let gate: ToolGate
    let control: any SelfControlling
    let log: SelfUndoLog

    private struct Plan {
        let edit: SelfEdit<SettingValue>
        let asks: Bool
    }

    public func isReadOnly(_ a: ModelsArguments) -> Bool { a.action == .show }

    public func call(arguments a: ModelsArguments) async throws -> String {
        let planned = Planned<Plan>()
        return try await gate.run(name, a.action.rawValue, Page.clip(a.entry ?? a.provider ?? "", 60), ask: { try await ask(a, planned) }) {
            switch a.action {
            case .show: return await show()
            case .undo: return try await log.undo(a.id.nonEmpty)
            case .set, .effort: return try await change(planned.take())
            }
        }
    }

    private func ask(_ a: ModelsArguments, _ planned: Planned<Plan>) async throws -> Ask? {
        switch a.action {
        case .show: return nil
        case .undo: return Ask("Undo \(a.id.nonEmpty ?? "the last change")", .reversibleWrite, workspace: true)
        case .set, .effort:
            let plan = planned.keep(try await plan(a))
            guard plan.edit.changes else { return nil }
            return plan.asks ? Ask("Change \(plan.edit.line)\nThis decides where Rick's replies run and where your messages can go.", .system, askEveryTime: true) : Ask("Set \(plan.edit.line)", .reversibleWrite, workspace: true)
        }
    }

    private static func spec(_ key: String) -> SettingSpec { SettingsSchema.byKey[key]! }

    private func plan(_ a: ModelsArguments) async throws -> Plan {
        let settings = await control.settings()
        switch a.action {
        case .set:
            let model = try canonical(.selection, a.entry, "entry")
            return plan("model", old: .text(settings.model ?? ""), new: .text(model), asks: true)
        case .effort:
            let provider = try canonical(.provider, a.provider, "provider")
            let level = try canonical(.effort, a.value, "value")
            var levels = settings.reasoningEffort
            levels[provider] = level == "default" ? nil : level
            return plan("reasoning_effort", old: .map(settings.reasoningEffort), new: .map(levels), asks: false)
        case .show, .undo:
            throw ChatError.invalidRequest("Nothing to change.")
        }
    }

    private func plan(_ key: String, old: SettingValue, new: SettingValue, asks: Bool) -> Plan {
        let (spec, control) = (Self.spec(key), control)
        return Plan(edit: SelfEdit(area: name, key: key, old: old, new: new, show: { $0.display }, read: { spec.read(from: await control.settings()) ?? .text("") }, write: { try await control.apply(spec, $0) }), asks: asks)
    }

    private func canonical(_ field: ModelField, _ text: String?, _ argument: String) throws -> String {
        guard let text = text.nonEmpty else { throw ChatError.invalidRequest("Give \(argument).") }
        guard let found = control.canonical(field, text) else {
            let hint = switch field {
            case .selection: "Use apple, pcc, or a provider name with its model, such as anthropic:claude-sonnet-5-5."
            case .effort: "Use default, off, low, medium or high."
            case .provider: "Use a provider name from show."
            }
            throw ChatError.invalidRequest("\(text) is not valid for \(argument). \(hint)")
        }
        return found
    }

    private func change(_ plan: Plan) async throws -> String {
        guard plan.edit.changes else { return "No change: \(plan.edit.key) is already \(plan.edit.new.display)." }
        let reported = try await plan.edit.apply(log: log, gate: gate)
        let warning = await unusable(in: await control.settings().model)
        return reported + (warning.map { "\n" + $0 } ?? "")
    }

    /// A model whose provider has no key or no agreement to receive data cannot answer, so say so.
    private func unusable(in model: String?) async -> String? {
        let name = String((model ?? "").prefix { $0 != ":" })
        guard let provider = await control.providers().first(where: { $0.name == name }), !provider.configured || !provider.consented else { return nil }
        return "It cannot answer until the person fixes it in Settings: " + (provider.configured ? "\(name) is not allowed to receive data yet." : "\(name) is not set up.")
    }

    private func show() async -> String {
        let (settings, providers) = (await control.settings(), await control.providers())
        let rows = providers.map { provider in
            let state = [provider.configured ? "set up" : "not set up", provider.consented ? "allowed" : "not allowed", settings.reasoningEffort[provider.name].map { "effort \($0)" }]
            return "\(provider.name): " + state.compactMap { $0 }.joined(separator: ", ")
        }
        return (["Selected model: " + (settings.model.nonEmpty ?? "none. Rick cannot answer until the person picks one in Settings."), "Providers:"] + rows).joined(separator: "\n")
    }
}
