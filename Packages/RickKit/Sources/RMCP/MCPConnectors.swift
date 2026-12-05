import Foundation
import RChat

/// A server Rick offers to add in one step. The catalog is `Resources/connectors.json`.
public struct MCPConnector: Codable, Sendable, Equatable, Identifiable {
    public enum Auth: String, Codable, Sendable {
        /// Rick signs in on its own when the server asks.
        case oauth
        /// The person pastes a key or token, kept in the Keychain.
        case key
        /// The person registers an OAuth client with the service and pastes its ID, and its secret if it has one.
        case byoClient
        case none
    }

    public struct Key: Codable, Sendable, Equatable {
        public var name: String
        public var label: String
        /// Where the value goes: an HTTP header or an environment variable, exactly one.
        public var header: String?
        public var env: String?
        /// Text before the value, such as `Bearer `.
        public var prefix: String?
        public var helpURL: String?
        public var secret: Bool
    }

    public var id: String
    public var title: String
    public var summary: String
    /// An SF Symbol name.
    public var icon: String
    public var url: String?
    public var command: String?
    public var args: [String]?
    public var auth: Auth
    public var keys: [Key]?
    /// What to add under Data Access when the service has a consent screen.
    public var scopes: [String]?
    public var helpURL: String
    public var note: String?

    public static let all: [MCPConnector] = {
        guard let url = Bundle.module.url(forResource: "connectors", withExtension: "json"), let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([MCPConnector].self, from: data)) ?? []
    }()

    /// Input names for a `byoClient` connector; every other input is named by its key.
    public static let clientID = "clientId"
    public static let clientSecret = "clientSecret"

    /// The entry for mcp.json and the secrets to save under `<id>.<name>` first. Secrets are never written to the entry, only `keychain:` references.
    public func server(inputs: [String: String]) throws -> (server: MCPServerConfig, secrets: [String: String]) {
        func value(_ name: String) -> String { inputs[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        var server = MCPServerConfig(name: id, transport: url == nil ? .stdio : .http, command: command ?? "", args: args ?? [], url: url ?? "")
        var secrets: [String: String] = [:]
        for key in keys ?? [] {
            guard !value(key.name).isEmpty else { throw ChatError.invalidRequest("\(key.label) is required.") }
            var stored = (key.prefix ?? "") + value(key.name)
            if key.secret {
                secrets["\(id).\(key.name)"] = value(key.name)
                stored = key.prefix.map { "\($0)${keychain:\(id).\(key.name)}" } ?? "keychain:\(id).\(key.name)"
            }
            if let header = key.header { server.headers[header] = stored } else if let env = key.env { server.env[env] = stored }
        }
        if auth == .byoClient {
            guard !value(Self.clientID).isEmpty else { throw ChatError.invalidRequest("The OAuth client ID is required.") }
            server.clientID = value(Self.clientID)
            if !value(Self.clientSecret).isEmpty {
                secrets["\(id).clientSecret"] = value(Self.clientSecret)
                server.clientSecret = "keychain:\(id).clientSecret"
            }
        }
        try server.validate()
        return (server, secrets)
    }
}
