import Foundation
import RChat
import RMCP

/// The driver's tools as of the snapshot bundled with Rick, so the tool list, and with it the cached prompt prefix, is the same bytes on every launch and needs no running driver.
/// Regenerate `cua-tools.json` from a new driver build's `tools/list` (and its `initialize` instructions) whenever the driver is updated.
public struct CuaToolCatalog: Sendable {
    public struct Entry: Sendable, Equatable {
        public let name: String
        public let description: String
        public let schema: JSONValue
    }

    public let driverVersion: String
    public let instructions: String
    public let entries: [Entry]

    public static let bundled: CuaToolCatalog = {
        guard let url = Bundle.module.url(forResource: "cua-tools", withExtension: "json"), let data = try? Data(contentsOf: url), let catalog = try? CuaToolCatalog(json: data) else {
            preconditionFailure("The cua-tools.json snapshot is missing or unreadable.")
        }
        return catalog
    }()

    init(json: Data) throws {
        let root = try JSONDecoder().decode(JSONValue.self, from: json)
        driverVersion = root["driverVersion"]?.string ?? ""
        instructions = root["instructions"]?.string ?? ""
        entries = (root["tools"]?.array ?? []).compactMap { tool in
            guard let name = tool["name"]?.string, let schema = tool["inputSchema"] else { return nil }
            return Entry(name: name, description: tool["description"]?.string ?? "", schema: schema)
        }
    }

    /// The tools in `names` that the snapshot holds, in name order. `session` goes on every driver call that takes one; `gate` runs before each call and `after` once it ends.
    public func tools(named names: Set<String> = CuaToolNames.all, session: String, host: CuaDriverHost = .shared, gate: @escaping CuaGate = { _, arguments in arguments }, after: @escaping CuaAfter = { _, _, _ in }) throws -> [CuaTool] {
        try entries.filter { names.contains($0.name) }.map { try CuaTool(entry: $0, session: session, host: host, gate: gate, after: after) }
    }
}
