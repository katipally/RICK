import RMCP
import SwiftUI

struct MCPPane: View {
    @Bindable var core: RickCore
    @Bindable var draft: SettingsDraft
    @Environment(\.settingsReport) private var report
    @State private var testing: Set<String> = []
    @State private var pendingRemoval: String?
    @State private var secretName = ""
    @State private var secretValue = ""
    @State private var browsing = false
    @ScaledMetric(relativeTo: .body) private var editorHeight = RickSize.editorTall

    var body: some View {
        SettingsSection("MCP connections", actionTitle: "Add…") { draft.showMCPImport.toggle() } content: {
            Text("Connect external tools while keeping AI inference local. Local stdio servers run installed commands; remote servers receive tool arguments. Each tool call is reviewable before it is sent.")
                .settingsFootnote(.rickTextSecondary)
            Button(browsing ? "Hide connectors" : "Browse connectors") { browsing.toggle() }.font(.rickCaption)
            if browsing { MCPCatalog(core: core) }
            if core.mcpServers.isEmpty { RickEmptyState(inline: "No MCP servers added") }
            ForEach(core.mcpServers) { server in
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    HStack(spacing: RickSpacing.sm) {
                        SettingsToggle("\(server.name)", footnote: "\(server.account.isEmpty ? "" : server.account + " · ")\(server.transport.rawValue) · MCP \(MCPConnection.versionLabel(server))",
                                       isOn: Binding(get: { server.enabled }, set: { value in report.perform { try await core.setMCPEnabled(server.name, value) } }))
                        Button(testing.contains(server.name) ? LocalizedStringKey("Testing…") : "Test") { test(server.name) }.disabled(!server.enabled || testing.contains(server.name))
                        if server.transport == .http {
                            if core.mcpStatus[server.name] == .needsSignIn && !testing.contains(server.name) { Button("Sign in") { test(server.name) }.disabled(!server.enabled) }
                            Button("Sign out") { report.perform { try await core.signOutMCP(server.name) } }.help("Forget the saved sign-in for this server")
                        }
                        Button { pendingRemoval = server.name } label: { Image(systemName: "trash") }
                            .buttonStyle(.rick(.ghost, size: .bare)).help("Remove connection").accessibilityLabel("Remove \(server.name)")
                    }
                    SettingsToggle("Ignore this server's tool hints", footnote: "A server can say a tool only reads. Rick then skips the card for it unless the name or arguments look like a change. Turn this on to be asked every time.",
                                   isOn: Binding(get: { server.ignoresHints }, set: { value in report.perform { try await core.setMCPIgnoresHints(server.name, value) } }))
                    if let status = core.mcpStatus[server.name] { StatusLabel(text: "\(status.text)", tone: Self.tone(of: status)) }
                    if server.transport == .http { MCPClientFields(core: core, server: server) }
                }
                .contextMenu {
                    Button("Test") { test(server.name) }.disabled(!server.enabled || testing.contains(server.name))
                    if server.transport == .http {
                        Button("Sign out") { report.perform { try await core.signOutMCP(server.name) } }
                    }
                    Button("Remove connection", role: .destructive) { pendingRemoval = server.name }
                }
            }
            if !core.mcpLiteralSecrets.isEmpty {
                Text("These values in mcp.json look like secrets and are stored in plain text: \(core.mcpLiteralSecrets.joined(separator: ", ")).").settingsFootnote(.rickTextSecondary)
                Button("Move to Keychain") { report.perform { try await core.moveMCPSecretsToKeychain() } }.font(.rickCaption)
            }
            Text("Keychain secrets").settingsFootnote(.rickTextSecondary)
            HStack {
                RickTextField("Name", text: $secretName)
                SecureField("Value", text: $secretValue).rickField()
                Button("Save") { report.perform { try MCPSecrets.set(secretValue, named: secretName); secretName = ""; secretValue = "" } }.disabled(secretName.isEmpty || secretValue.isEmpty)
            }
            Text("Use a saved secret in headers or env as keychain:NAME, or ${keychain:NAME} inside a longer value.").settingsFootnote()
            if draft.showMCPImport {
                Text("Paste an mcpServers JSON configuration").settingsFootnote(.rickTextSecondary)
                TextEditor(text: $draft.mcpJSON).font(.rickMono).writingToolsBehavior(.disabled).frame(height: editorHeight)
                    .scrollContentBackground(.hidden).rickCard(padding: RickSpacing.sm, radius: RickRadius.control)
                    .dropDestination(for: URL.self) { urls, _ in
                        guard let url = urls.first(where: { $0.pathExtension.lowercased() == "json" }) else { return false }
                        let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        report.attempt { draft.mcpJSON = try String(contentsOf: url, encoding: .utf8) }
                        return true
                    }
                HStack {
                    Button("Example") { draft.mcpJSON = "{\n  \"mcpServers\": {\n    \"my-server\": {\n      \"command\": \"/absolute/path/to/server\",\n      \"args\": []\n    }\n  }\n}" }
                    Button("Add servers") { report.perform { try await core.addMCPs(draft.mcpJSON); draft.mcpJSON = ""; draft.showMCPImport = false } }.disabled(draft.mcpJSON.isEmpty)
                }.font(.rickCaption)
                Text("Use command/args/env for stdio, or url/headers for Streamable HTTP. The MCP version is negotiated automatically unless protocolVersion is set (2025-03-26, 2025-06-18, 2025-11-25 and 2026-07-28 are supported). Values are saved in ~/.rick/mcp.json, not encrypted. Use ${ENV_VAR} references for secrets available in Rick’s launch environment, or keychain:NAME for secrets saved below. Remote servers that need OAuth open a sign-in sheet on the first call. Add an \"account\" label to list one service twice. Remote servers can ask you for typed values; each request shows which server asked. Resources and prompts are not supported yet.")
                    .settingsFootnote()
            }
        }
        .heldConfirmationDialog("Remove this MCP connection?", item: $pendingRemoval) { name in
            Button("Remove \(name)", role: .destructive) { report.perform { try await core.removeMCP(name) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func test(_ name: String) {
        testing.insert(name)
        Task { await core.testMCP(name); testing.remove(name) }
    }

    static func tone(of status: MCPTestStatus) -> RickTone {
        switch status {
        case .connected: .success
        case .connecting: .neutral
        case .needsSignIn: .warning
        case .failed: .error
        }
    }
}

/// The OAuth client for servers that issue one by hand. Left empty, Rick registers itself.
private struct MCPClientFields: View {
    @Bindable var core: RickCore
    let server: MCPServerConfig
    @Environment(\.settingsReport) private var report
    @State private var clientID = ""
    @State private var secretName = ""

    private static func secretName(of server: MCPServerConfig) -> String { String(server.clientSecret.dropFirst("keychain:".count)) }

    var body: some View {
        SettingsDisclosure("Advanced") {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                RickTextField("OAuth client ID", text: $clientID)
                RickTextField("Client secret, as a Keychain name (optional)", text: $secretName)
                Text("Use these when the service gave you a client ID instead of letting Rick register. Save the secret under Keychain secrets first. Rick signs in at a local http://127.0.0.1 address, so register that redirect with the service.")
                    .settingsFootnote()
                Button("Save") { report.perform { try await core.setMCPClient(server.name, id: clientID, secretName: secretName) } }
                    .disabled(clientID == server.clientID && secretName == Self.secretName(of: server))
            }
        }
        .onAppear { clientID = server.clientID; secretName = Self.secretName(of: server) }
    }
}
