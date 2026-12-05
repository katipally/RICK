import Foundation

public enum MCPDependencyStatus: Sendable, Equatable {
    case configured, connected, missing, disabled, needsSignIn
    case error(String)
}

/// The outcome of testing one MCP server from Settings.
public enum MCPTestStatus: Sendable, Equatable {
    case connecting
    case connected(tools: Int)
    case needsSignIn
    case failed(String)

    public var text: String {
        switch self {
        case .connecting: String(localized: "Connecting…", bundle: .module, comment: "MCP server status while a test connection is running")
        case .connected(let tools): String(localized: "Connected · \(tools) tools", bundle: .module, comment: "MCP server status after a successful test; the argument is the number of tools the server offers")
        case .needsSignIn: String(localized: "Needs sign-in. Choose Test to sign in.", bundle: .module, comment: "MCP server status when the server asked for authorization and the person has not completed the sign-in")
        case .failed(let reason): reason
        }
    }
}

/// What a skill's MCP dependencies resolved to for one turn.
public struct SkillMCPPlan: Sendable {
    public struct Selection: Sendable {
        public let server: String
        public let info: MCPToolInfo
        public init(server: String, info: MCPToolInfo) { self.server = server; self.info = info }
    }
    /// At most `MCPRegistry.directToolLimit`, in the order the skill declared them.
    public var tools: [Selection] = []
    /// One entry per dependency that could not be used, e.g. `files (not in mcp.json)`.
    public var unavailable: [String] = []

    public init(tools: [Selection] = [], unavailable: [String] = []) { self.tools = tools; self.unavailable = unavailable }

    public var unavailableLine: String? {
        unavailable.isEmpty ? nil : "MCP unavailable for this skill: \(unavailable.joined(separator: ", ")). Do not claim to use these tools; tell the user if the task needs them."
    }
}

extension MCPRegistry {
    public static let directToolLimit = 8

    /// Connects every declared server at once and picks the skill's tools. A server that is missing, disabled,
    /// or slower than `timeout` is reported in `unavailable` and never fails the turn.
    /// O(S) concurrent connects plus O(T) over the combined catalogs.
    public func prepare(_ dependencies: [MCPDependency], timeout: Duration = .seconds(15)) async -> SkillMCPPlan {
        let catalogs = await withTaskGroup(of: (Int, [MCPToolInfo]?).self) { group in
            for (index, dependency) in dependencies.enumerated() where (try? configuration(dependency.server)) != nil {
                group.addTask { (index, await self.catalog(of: dependency.server, timeout: timeout)) }
            }
            var found: [Int: [MCPToolInfo]] = [:]
            for await (index, tools) in group { if let tools { found[index] = tools } }
            return found
        }
        var plan = SkillMCPPlan()
        for (index, dependency) in dependencies.enumerated() {
            switch status(of: dependency.server) {
            case .missing: plan.unavailable.append("\(dependency.server) (not in mcp.json)"); continue
            case .disabled: plan.unavailable.append("\(dependency.server) (disabled)"); continue
            default: break
            }
            guard let catalog = catalogs[index] else { plan.unavailable.append("\(dependency.server) (could not connect)"); continue }
            let byName = Dictionary(uniqueKeysWithValues: catalog.map { ($0.name, $0) })
            let wanted = dependency.tools.isEmpty ? catalog : dependency.tools.compactMap { name -> MCPToolInfo? in
                if byName[name] == nil { plan.unavailable.append("\(dependency.server)/\(name) (no such tool)") }
                return byName[name]
            }
            plan.tools += wanted.map { SkillMCPPlan.Selection(server: dependency.server, info: $0) }
        }
        plan.tools = Array(plan.tools.prefix(Self.directToolLimit))
        return plan
    }

    private func catalog(of server: String, timeout: Duration) async -> [MCPToolInfo]? {
        await withTaskGroup(of: [MCPToolInfo]?.self) { group in
            group.addTask { try? await self.tools(server: server) }
            group.addTask { try? await Task.sleep(for: timeout); return nil }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}
