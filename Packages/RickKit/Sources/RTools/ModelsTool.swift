import Foundation
import FoundationModels
import RChat
import RHome

@Generable public enum ModelsAction: String, Sendable { case show, add, set, remove, move, model, aux, effort, undo }

@Generable public struct ModelsArguments: Sendable {
    public var action: ModelsAction
    @Guide(description: "add and set: a chain line: local, pcc, auto, or a provider with an optional model such as anthropic:claude-sonnet-5-5") public var entry: String?
    @Guide(description: "set, remove and move: the hop's number from show, counting from 1. add: where to insert; omit to append") public var position: Int?
    @Guide(description: "move: the number to move the hop to") public var to: Int?
    @Guide(description: "model and effort: a provider name from show") public var provider: String?
    @Guide(description: "model: the model id; empty returns to the provider's default. effort: default, off, low, medium or high. aux: same, local, pcc or provider[:model]") public var value: String?
    @Guide(description: "aux: fast, vision or voice") public var slot: String?
    @Guide(description: "undo: the id a change gave. Omit for the latest") public var id: String?
}

/// Where Rick's replies and side jobs run. The chain and the places a job may go decide where the person's words travel, so changing them shows a card; the thinking level only changes effort, so it applies at once. Keys never appear here.
public struct ModelsTool: Tool, ReadOnlyCall {
    public let name = "models"
    public let description = "Which AI models Rick uses: show the chain, side-job slots, providers and thinking level; add, set, remove or move chain hops; set a provider's model, a side-job slot or thinking effort; undo. Changes to where replies run ask first. Never keys."
    static let chainLimit = 12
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
        return try await gate.run(name, a.action.rawValue, Page.clip(a.entry ?? a.provider ?? a.slot ?? "", 60), ask: { try await ask(a, planned) }) {
            switch a.action {
            case .show: return await show()
            case .undo: return try await log.undo(a.id.nonEmpty)
            case .add, .set, .remove, .move, .model, .aux, .effort: return try await change(planned.take())
            }
        }
    }

    private func ask(_ a: ModelsArguments, _ planned: Planned<Plan>) async throws -> Ask? {
        switch a.action {
        case .show: return nil
        case .undo: return Ask("Undo \(a.id.nonEmpty ?? "the last change")", .reversibleWrite, workspace: true)
        case .add, .set, .remove, .move, .model, .aux, .effort:
            let plan = planned.keep(try await plan(a))
            guard plan.edit.changes else { return nil }
            return plan.asks ? Ask("Change \(plan.edit.line)\nThis decides where Rick's replies run and where your messages can go.", .system, askEveryTime: true) : Ask("Set \(plan.edit.line)", .reversibleWrite, workspace: true)
        }
    }

    private static func spec(_ key: String) -> SettingSpec { SettingsSchema.byKey[key]! }

    private func plan(_ a: ModelsArguments) async throws -> Plan {
        let settings = await control.settings()
        switch a.action {
        case .add, .set, .remove, .move:
            let chain = try editedChain(a, settings.modelChain)
            return plan("model_chain", old: .list(settings.modelChain), new: .list(chain), asks: true)
        case .model:
            let provider = try canonical(.provider, a.provider, "provider")
            let id = a.value.nonEmpty
            var models = settings.cloudModels
            models[provider] = id == "default" ? nil : id
            return plan("cloud_models", old: .map(settings.cloudModels), new: .map(models), asks: true)
        case .aux:
            let slot = try canonical(.auxSlot, a.slot, "slot")
            let choice = try canonical(.auxChoice, a.value, "value")
            var slots = settings.auxModels
            slots[slot] = choice == "same" ? nil : choice
            return plan("aux_models", old: .map(settings.auxModels), new: .map(slots), asks: true)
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
        return Plan(edit: SelfEdit(area: name, key: key, old: old, new: new, show: { $0.display }, read: { spec.read(from: await control.settings()) }, write: { try await control.apply(spec, $0) }), asks: asks)
    }

    private func canonical(_ field: ModelField, _ text: String?, _ argument: String) throws -> String {
        guard let text = text.nonEmpty else { throw ChatError.invalidRequest("Give \(argument).") }
        guard let found = control.canonical(field, text) else {
            let hint = switch field {
            case .chainEntry: "Use local, pcc, auto, or a provider name with an optional :model."
            case .auxChoice: "Use same, local, pcc, or a provider name with an optional :model."
            case .auxSlot: "Use fast, vision or voice."
            case .effort: "Use default, off, low, medium or high."
            case .provider: "Use a provider name from show."
            }
            throw ChatError.invalidRequest("\(text) is not valid for \(argument). \(hint)")
        }
        return found
    }

    private func editedChain(_ a: ModelsArguments, _ current: [String]) throws -> [String] {
        var chain = current
        func hop(_ number: Int?, _ argument: String) throws -> Int {
            guard let number, chain.indices.contains(number - 1) else { throw ChatError.invalidRequest("\(argument) is a hop number from 1 to \(chain.count). Find it with show.") }
            return number - 1
        }
        func entry() throws -> String {
            let line = try canonical(.chainEntry, a.entry, "entry")
            guard !chain.contains(line) else { throw ChatError.invalidRequest("\(line) is already in the chain.") }
            return line
        }
        switch a.action {
        case .add:
            let line = try entry()
            guard chain.count < Self.chainLimit else { throw ChatError.invalidRequest("The chain holds at most \(Self.chainLimit) hops.") }
            chain.insert(line, at: a.position.map { min(max($0, 1), chain.count + 1) - 1 } ?? chain.count)
        case .set:
            let index = try hop(a.position, "position")
            chain[index] = try entry()
        case .remove:
            let index = try hop(a.position, "position")
            guard chain.count > 1 else { throw ChatError.invalidRequest("The chain keeps at least one hop. Add another first, or leave this one.") }
            chain.remove(at: index)
        case .move:
            let from = try hop(a.position, "position"), to = try hop(a.to, "to")
            chain.insert(chain.remove(at: from), at: to)
        default: break
        }
        return chain
    }

    private func change(_ plan: Plan) async throws -> String {
        guard plan.edit.changes else { return "No change: \(plan.edit.key) is already \(plan.edit.new.display)." }
        let reported = try await plan.edit.apply(log: log, gate: gate)
        let warning = await unusable(in: await control.settings().modelChain)
        return reported + (warning.map { "\n" + $0 } ?? "")
    }

    /// A hop that names a provider without a key or without the person's agreement is skipped, so say so.
    private func unusable(in chain: [String]) async -> String? {
        let providers = await control.providers()
        let blocked = chain.compactMap { line -> String? in
            let name = String(line.prefix { $0 != ":" })
            guard let provider = providers.first(where: { $0.name == name }), !provider.configured || !provider.consented else { return nil }
            return provider.configured ? "\(name) is not allowed to receive data yet" : "\(name) is not set up"
        }
        return blocked.isEmpty ? nil : "Skipped until the person fixes it in Settings: " + blocked.joined(separator: "; ") + "."
    }

    private func show() async -> String {
        let (settings, providers) = (await control.settings(), await control.providers())
        let chain = settings.modelChain.enumerated().map { "\($0.offset + 1) \($0.element)" }
        let slots = settings.auxModels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        let rows = providers.map { provider in
            let state = [provider.configured ? "set up" : "not set up", provider.consented ? "allowed" : "not allowed", provider.model.isEmpty ? nil : "model \(provider.model)", settings.reasoningEffort[provider.name].map { "effort \($0)" }]
            return "\(provider.name): " + state.compactMap { $0 }.joined(separator: ", ")
        }
        return (["Chain, tried in order:"] + chain + ["Side jobs (fast, vision, voice; unset means same as the chat): " + (slots.isEmpty ? "all same" : slots.joined(separator: ", ")), "Providers:"] + rows).joined(separator: "\n")
    }
}
