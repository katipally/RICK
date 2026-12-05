import RChat
import RMCP
import SwiftUI

/// The built-in connectors as rows. Choosing one opens its setup sheet.
struct MCPCatalog: View {
    @Bindable var core: RickCore
    @State private var selected: MCPConnector?

    private static func badge(_ auth: MCPConnector.Auth) -> LocalizedStringKey {
        switch auth {
        case .oauth: "Sign in"
        case .key: "API key"
        case .byoClient: "Your OAuth client"
        case .none: "No sign-in"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            ForEach(MCPConnector.all) { connector in
                Button { selected = connector } label: {
                    HStack(spacing: RickSpacing.sm) {
                        Image(systemName: connector.icon).frame(width: RickSize.rowIcon).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                            Text(connector.title).font(.rickBody).foregroundStyle(Color.rickTextPrimary)
                            Text(connector.summary).settingsFootnote(.rickTextSecondary)
                        }
                        Spacer(minLength: RickSpacing.sm)
                        if core.mcpServers.contains(where: { $0.name == connector.id }) { StatusLabel(text: "Installed", tone: .success) }
                        else { Text(Self.badge(connector.auth)).font(.rickCaption).foregroundStyle(Color.rickTextTertiary) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.rick(.ghost, size: .bare))
            }
        }
        .heldSheet(isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
            if let selected { MCPConnectorSheet(core: core, connector: selected) }
        }
    }
}

private struct MCPConnectorSheet: View {
    @Bindable var core: RickCore
    let connector: MCPConnector
    @Environment(\.dismiss) private var dismiss
    @State private var inputs: [String: String] = [:]
    @State private var busy = false
    @State private var installed = false
    @State private var confirmingReplace = false
    @State private var refusal: String?

    private var exists: Bool { core.mcpServers.contains { $0.name == connector.id } }
    private var required: [String] { (connector.keys ?? []).map(\.name) + (connector.auth == .byoClient ? [MCPConnector.clientID] : []) }
    private var complete: Bool { required.allSatisfy { !(inputs[$0] ?? "").trimmingCharacters(in: .whitespaces).isEmpty } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RickSpacing.md) {
                Text(connector.title).font(.rickTitle).accessibilityAddTraits(.isHeader)
                Text(connector.summary).font(.rickBody)
                if let note = connector.note { Text(note).settingsFootnote(.rickTextSecondary) }
                if let scopes = connector.scopes { Text("Scopes to add under Data Access: \(scopes.joined(separator: ", "))").settingsFootnote() }
                if let help = URL(string: connector.helpURL) { Link("Setup guide", destination: help).font(.rickCaption) }
                fields
                if exists && !installed { StatusLabel(text: "A connection named \(connector.id) already exists. Connecting replaces it.", tone: .warning) }
                if let refusal { StatusLabel(text: "\(refusal)", tone: .error) }
                if let status = core.mcpStatus[connector.id], installed { StatusLabel(text: "\(status.text)", tone: MCPPane.tone(of: status)) }
                HStack(spacing: RickSpacing.sm) {
                    if busy { ProgressView().controlSize(.small) }
                    Spacer(minLength: 0)
                    Button(installed ? "Done" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    if !installed { Button(connector.auth == .oauth ? "Connect" : "Save and connect") { exists ? (confirmingReplace = true) : connect() }.buttonStyle(.rick(.primary)).keyboardShortcut(.defaultAction).disabled(busy || !complete) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(RickSpacing.lg)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(minWidth: RickSize.sheetMin, idealWidth: RickSize.sheetIdeal, maxWidth: RickSize.sheetMax)
        .background(Color.rickSolid)
        .heldConfirmationDialog("Replace the existing \(connector.title) connection?", isPresented: $confirmingReplace) {
            Button("Replace", role: .destructive) { connect() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func input(_ name: String) -> Binding<String> { Binding(get: { inputs[name] ?? "" }, set: { inputs[name] = $0 }) }

    @ViewBuilder private var fields: some View {
        ForEach(connector.keys ?? [], id: \.name) { key in
            if key.secret { SecureField(key.label, text: input(key.name)).rickField() }
            else { RickTextField(LocalizedStringResource(stringLiteral: key.label), text: input(key.name)) }
        }
        if connector.auth == .byoClient {
            RickTextField("OAuth client ID", text: input(MCPConnector.clientID))
            SecureField("Client secret (optional)", text: input(MCPConnector.clientSecret)).rickField()
            Text("Rick signs in at a local http://127.0.0.1 address. Google Desktop clients accept it as is; other services need it added as a redirect URL. The secret is saved to your Keychain.").settingsFootnote()
        } else if connector.auth == .key {
            Text("The key is saved to your Keychain, not to mcp.json.").settingsFootnote()
        }
    }

    private func connect() {
        busy = true; refusal = nil
        Task {
            do { try await core.installConnector(connector, inputs: inputs, replacing: exists); installed = true }
            catch { refusal = (error as? ChatError)?.userMessage ?? error.localizedDescription }
            busy = false
        }
    }
}
