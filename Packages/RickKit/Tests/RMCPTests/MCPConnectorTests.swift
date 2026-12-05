import Foundation
import Testing
@testable import RMCP

struct MCPConnectorTests {
    @Test func catalogDecodesWithUniqueIDsAndOneEndpointEach() {
        let all = MCPConnector.all
        #expect(all.count >= 10)
        #expect(Set(all.map(\.id)).count == all.count)
        for connector in all {
            #expect((connector.url == nil) != (connector.command == nil), "\(connector.id) needs exactly one of url or command")
            #expect(connector.url.map { $0.hasPrefix("https://") } ?? true, "\(connector.id) url")
            #expect(!connector.title.isEmpty && !connector.summary.isEmpty && !connector.icon.isEmpty)
            #expect(URL(string: connector.helpURL)?.scheme == "https")
        }
    }

    @Test func keySpecsAreValid() {
        for connector in MCPConnector.all {
            #expect((connector.auth == .key) == !(connector.keys ?? []).isEmpty, "\(connector.id) keys match auth")
            for key in connector.keys ?? [] {
                #expect((key.header == nil) != (key.env == nil), "\(connector.id).\(key.name) needs a header or an env")
                #expect("\(connector.id).\(key.name)".range(of: "^[A-Za-z0-9_.-]{1,64}$", options: .regularExpression) != nil)
                #expect(!key.label.isEmpty)
            }
        }
    }

    @Test func everyEntryBuildsAValidServer() throws {
        for connector in MCPConnector.all {
            var inputs = [MCPConnector.clientID: "client-id"]
            for key in connector.keys ?? [] { inputs[key.name] = "value" }
            let built = try connector.server(inputs: inputs)
            #expect(built.server.name == connector.id)
        }
    }

    @Test func keyConnectorStoresTheSecretAndWritesAReference() throws {
        let github = try #require(MCPConnector.all.first { $0.id == "github" })
        let built = try github.server(inputs: ["token": " ghp_abc \n"])
        #expect(built.secrets == ["github.token": "ghp_abc"])
        #expect(built.server.headers == ["Authorization": "Bearer ${keychain:github.token}"])
        #expect(built.server.transport == .http)
        #expect(built.server.clientID.isEmpty)
        #expect(MCPSecrets.literals(in: [built.server]).isEmpty)
        #expect(throws: (any Error).self) { try github.server(inputs: [:]) }
    }

    @Test func bringYourOwnClientMapsToTheClientFields() throws {
        let gmail = try #require(MCPConnector.all.first { $0.id == "gmail" })
        let withSecret = try gmail.server(inputs: [MCPConnector.clientID: " abc.apps.googleusercontent.com ", MCPConnector.clientSecret: "shh"])
        #expect(withSecret.server.clientID == "abc.apps.googleusercontent.com")
        #expect(withSecret.server.clientSecret == "keychain:gmail.clientSecret")
        #expect(withSecret.secrets == ["gmail.clientSecret": "shh"])
        let publicClient = try gmail.server(inputs: [MCPConnector.clientID: "abc"])
        #expect(publicClient.server.clientSecret.isEmpty && publicClient.secrets.isEmpty)
        #expect(throws: (any Error).self) { try gmail.server(inputs: [:]) }
    }

    @Test func oauthConnectorNeedsNoInput() throws {
        let notion = try #require(MCPConnector.all.first { $0.id == "notion" })
        let built = try notion.server(inputs: [:])
        #expect(built.server == MCPServerConfig(name: "notion", transport: .http, url: "https://mcp.notion.com/mcp"))
        #expect(built.secrets.isEmpty)
    }

    @Test func entryRoundTripsThroughMCPJSON() throws {
        let gmail = try #require(MCPConnector.all.first { $0.id == "gmail" })
        let built = try gmail.server(inputs: [MCPConnector.clientID: "abc", MCPConnector.clientSecret: "shh"])
        let decoded = try MCPServerConfig.decodeFile(try MCPServerConfig.fileData([built.server]))
        #expect(decoded == [built.server])
    }
}
