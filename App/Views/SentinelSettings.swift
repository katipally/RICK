import RChat
import RHome
import SwiftUI

extension RickCore {
    func setSentinelMode(_ mode: SentinelMode) throws { try settingsFile.update { $0.sentinelMode = mode } }

    /// Puts a website on one list and takes it off the other, so a domain is never allowed and blocked at once.
    func addSentinelDomain(_ text: String, blocked: Bool) throws {
        guard let domain = Sentinel.normalize(text) else { throw ChatError.invalidRequest(String(localized: "Enter a website such as example.com.")) }
        try settingsFile.update {
            if blocked { $0.sentinelAllow.removeAll { $0 == domain }; if !$0.sentinelBlock.contains(domain) { $0.sentinelBlock.append(domain) } }
            else { $0.sentinelBlock.removeAll { $0 == domain }; if !$0.sentinelAllow.contains(domain) { $0.sentinelAllow.append(domain) } }
        }
    }

    func removeSentinelDomain(_ domain: String, blocked: Bool) throws {
        try settingsFile.update { if blocked { $0.sentinelBlock.removeAll { $0 == domain } } else { $0.sentinelAllow.removeAll { $0 == domain } } }
    }
}

/// Settings > Privacy: which requests Sentinel watches, and the websites it lets through or refuses.
struct SentinelSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        let settings = core.settingsFile.value
        SettingsSection("Sentinel") {
            RickSegmented(label: "Sentinel", options: SentinelMode.allCases, selection: Binding(get: { settings.sentinelMode }, set: { value in report.attempt { try core.setSentinelMode(value) } }),
                          title: Self.title)
            Text(Self.footnote(settings.sentinelMode)).settingsFootnote()
            if settings.sentinelMode != .off {
                if core.settingsFile.value.approvalMode == .auto { Text("Approvals are on Auto, so Sentinel only refuses blocked websites and does not ask about new ones. Unattended runs still decline new websites.").settingsFootnote(.rickWarning) }
                DomainList(core: core, title: "Always allowed", domains: settings.sentinelAllow, blocked: false)
                DomainList(core: core, title: "Always blocked", domains: settings.sentinelBlock, blocked: true)
            }
        }
    }

    private static func title(_ mode: SentinelMode) -> String {
        switch mode {
        case .background: String(localized: "Background tasks")
        case .all: String(localized: "All turns")
        case .off: String(localized: "Off")
        }
    }

    private static func footnote(_ mode: SentinelMode) -> LocalizedStringKey {
        switch mode {
        case .background: "While a task, routine or outside program (rick mcp serve) runs without you watching, Rick asks before its web pages, browser, MCP servers and shell commands reach a website you have not allowed. A run started unattended cannot ask, so it is declined. Normal chat is not interrupted."
        case .all: "Rick asks before any reply, task or routine reaches a website you have not allowed."
        case .off: "Rick does not check which websites a request reaches."
        }
    }
}

private struct DomainList: View {
    @Bindable var core: RickCore
    let title: LocalizedStringKey
    let domains: [String]
    let blocked: Bool
    @State private var entry = ""
    @Environment(\.settingsReport) private var report

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text(title).font(.rickCaption.weight(.semibold))
            ForEach(domains, id: \.self) { domain in
                HStack(spacing: RickSpacing.md) {
                    Text(domain).font(.rickRow).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button("Remove", role: .destructive) { report.attempt { try core.removeSentinelDomain(domain, blocked: blocked) } }
                }
            }
            HStack(spacing: RickSpacing.sm) {
                TextField("example.com", text: $entry).rickField().autocorrectionDisabled().onSubmit(add)
                Button("Add", action: add).disabled(entry.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if domains.isEmpty { Text(blocked ? "Nothing blocked." : "Nothing allowed yet. Allow this domain on a card adds it here.").settingsFootnote() }
            else { Text("A website covers its subdomains too.").settingsFootnote() }
        }
    }

    private func add() {
        report.attempt { try core.addSentinelDomain(entry, blocked: blocked) }
        if report.message == nil { entry = "" }
    }
}
