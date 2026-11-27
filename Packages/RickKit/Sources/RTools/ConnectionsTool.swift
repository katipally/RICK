import Foundation
import FoundationModels
import RChat
import RHome
import RToolsCore

@Generable public enum ConnectionsAction: String, Sendable { case list, enable, disable, undo }

@Generable public struct ConnectionsArguments: Sendable {
    public var action: ConnectionsAction
    @Guide(description: "list: only this kind. enable and disable: narrows a name two kinds share. One of mcp, skill, source, app") public var kind: String?
    @Guide(description: "enable and disable: the name from list. An app command is bundle id/command") public var name: String?
    @Guide(description: "undo: the id a change gave. Omit for the latest") public var id: String?
}

/// What Rick reaches out to and the person can switch: MCP servers, skills, personal sources and app commands. Switching one on lets Rick use something new, so it asks; switching one off applies at once and can be undone.
public struct ConnectionsTool: Tool, ReadOnlyCall {
    public let name = "connections"
    public let description = "Rick's connections: MCP servers, skills, personal sources and app commands. list, enable, disable, undo. Only on the user's own request; a change can be undone with the id it gives."
    static let listLimit = 40
    let gate: ToolGate
    let control: any SelfControlling
    let log: SelfUndoLog

    public func isReadOnly(_ a: ConnectionsArguments) -> Bool { a.action == .list }

    public func call(arguments a: ConnectionsArguments) async throws -> String {
        let planned = Planned<SelfEdit<Bool>>()
        return try await gate.run(name, a.action.rawValue, Page.clip(a.name ?? a.kind ?? "", 60), ask: { try await ask(a, planned) }) {
            switch a.action {
            case .list: return try await list(a)
            case .undo: return try await log.undo(a.id.nonEmpty)
            case .enable, .disable: return try await switchOne(planned.take(), name: a.name.nonEmpty ?? "")
            }
        }
    }

    private func ask(_ a: ConnectionsArguments, _ planned: Planned<SelfEdit<Bool>>) async throws -> Ask? {
        switch a.action {
        case .list: return nil
        case .undo: return Ask("Undo \(a.id.nonEmpty ?? "the last change")", .reversibleWrite, workspace: true)
        case .enable, .disable:
            let edit = planned.keep(try await plan(a))
            guard edit.changes else { return nil }
            return edit.new ? Ask("Switch on \(edit.key)\nRick will be able to use it.", .system, askEveryTime: true) : Ask("Switch off \(edit.key)", .reversibleWrite, workspace: true)
        }
    }

    private func parsedKind(_ text: String?) throws -> Connection.Kind? {
        guard let text = text.nonEmpty else { return nil }
        guard let kind = Connection.Kind(rawValue: text.lowercased()) else { throw ChatError.invalidRequest("kind is one of \(Connection.Kind.allCases.map(\.rawValue).joined(separator: ", ")).") }
        return kind
    }

    private func target(_ a: ConnectionsArguments) async throws -> Connection {
        guard let name = a.name.nonEmpty else { throw ChatError.invalidRequest("Give name from list.") }
        let kind = try parsedKind(a.kind)
        let found = await control.connections().filter { $0.name == name && (kind == nil || $0.kind == kind) }
        guard let only = found.first else { throw ChatError.invalidRequest("Nothing is named \(name). Find it with list.") }
        guard found.count == 1 else { throw ChatError.invalidRequest("\(found.map(\.kind.rawValue).joined(separator: " and ")) both have \(name). Give kind.") }
        return only
    }

    private func plan(_ a: ConnectionsArguments) async throws -> SelfEdit<Bool> {
        let target = try await target(a), control = control
        let (kind, name) = (target.kind, target.name)
        return SelfEdit(area: self.name, key: "\(kind.rawValue) \(name)", old: target.enabled, new: a.action == .enable, show: { $0 ? "on" : "off" },
                        read: { await control.connections().first { $0.kind == kind && $0.name == name }?.enabled }, write: { try await control.setConnection(kind, name, enabled: $0) })
    }

    private func switchOne(_ edit: SelfEdit<Bool>, name: String) async throws -> String {
        guard edit.changes else { return "\(name) is already \(edit.show(edit.new))." }
        return try await edit.apply(log: log, gate: gate)
    }

    private func list(_ a: ConnectionsArguments) async throws -> String {
        let kind = try parsedKind(a.kind)
        let all = await control.connections().filter { kind == nil || $0.kind == kind }
        guard !all.isEmpty else { return "Nothing is connected." }
        let rows = all.prefix(Self.listLimit).map { "\($0.kind.rawValue) | \($0.name) | \($0.enabled ? "on" : "off")" + ($0.detail.isEmpty ? "" : " | " + Page.clip($0.detail, 80)) }
        gate.showList("Connections", all.prefix(Self.listLimit).map { WidgetNode.Item(title: $0.name, detail: "\($0.kind.rawValue), \($0.enabled ? "on" : "off")") })
        return rows.joined(separator: "\n") + (all.count > Self.listLimit ? "\n(+\(all.count - Self.listLimit) more: give kind)" : "")
    }
}
