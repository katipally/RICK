import Foundation
import RChat
import RMCP

/// The driver's tools as of the snapshot bundled with Rick, so the tool list, and with it the cached prompt prefix, is the same bytes on every launch and needs no running driver.
/// Regenerate `driver-tools.json` from a new driver build's `tools/list` (and its `initialize` instructions) whenever the driver is updated.
public struct DriverToolCatalog: Sendable {
    public struct Entry: Sendable, Equatable {
        public let name: String
        public let description: String
        public let schema: JSONValue
    }

    public let driverVersion: String
    public let instructions: String
    public let entries: [Entry]

    public static let bundled: DriverToolCatalog = {
        guard let url = Bundle.module.url(forResource: "driver-tools", withExtension: "json"), let data = try? Data(contentsOf: url), let catalog = try? DriverToolCatalog(json: data) else {
            preconditionFailure("The driver-tools.json snapshot is missing or unreadable.")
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

    /// The tools in `names` that the snapshot holds, in name order. `session` goes on every driver call that takes one; `gate` runs before each call, `after` once it ends and `refine` on the result of one that worked.
    /// Each call is a step on `trace` for as long as it runs, worded by `describe`.
    public func tools(named names: Set<String> = DriverToolNames.all, session: String, host: DriverHost = .shared, gate: @escaping DriverGate = { _, arguments in arguments }, after: @escaping DriverAfter = { _, _, _ in },
                      refine: @escaping DriverRefine = { _, _, result in result }, trace: ToolTrace = ToolTrace(), describe: @escaping DriverDescribe = { tool, arguments in DriverActivity.line(tool, arguments.object ?? [:]) },
                      locate: @escaping DriverLocate = { _ in [:] }) throws -> [DriverTool] {
        try entries.filter { names.contains($0.name) }.map { try DriverTool(entry: $0, session: session, host: host, gate: gate, after: after, refine: refine, trace: trace, describe: describe, locate: locate) }
    }
}
