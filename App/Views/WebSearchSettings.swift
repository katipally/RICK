import RChat
import RModels
import RTools
import SwiftUI

/// Settings > Brain > Web search: which way `web search` runs for the selected model and why, and the Tavily key used when that model's provider has no search Rick can use.
struct WebSearchSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var key = ""
    @State private var path: SearchPath?
    @State private var keySaved = false
    /// Bumped by a save or a removal, so the path is read again.
    @State private var revision = 0

    var body: some View {
        SettingsSection("Web search") {
            switch path {
            case .provider(let backend)?:
                StatusLabel(text: "Using \(backend.name)", tone: .success)
                Text("Each search is a short request of its own to the selected model, billed to your \(core.selectedModel?.provider?.company ?? "") key. A Tavily key is used only with a model whose provider has no search Rick can use.").settingsFootnote()
            case .key(let backend, let gap)?:
                StatusLabel(text: "Using your \(backend.name) key", tone: .success)
                Text("\(gap) Search words go to Tavily.").settingsFootnote()
            case .unavailable(let reason)?:
                StatusLabel(text: "Web search is off", tone: .warning)
                Text("\(reason) Add a Tavily key below, or choose a model from Anthropic, OpenAI, OpenRouter or MiniMax. Rick can still read a page whose address it has.").settingsFootnote()
            case nil: EmptyView()
            }
            keyRow
        }
        .task(id: "\(core.selectedModel?.setting ?? "") \(revision)") {
            let router = core.router()
            let read = await Task.detached(priority: .utility) { () -> (SearchPath, Bool) in
                let stored = TavilySearch.stored()
                return (router.searchPath(key: stored), stored != nil)
            }.value
            if !Task.isCancelled { (path, keySaved) = read }
        }
    }

    @ViewBuilder private var keyRow: some View {
        if keySaved {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.md) {
                StatusLabel(text: "Tavily key saved", tone: .success)
                Spacer(minLength: RickSpacing.sm)
                Button("Remove", role: .destructive) { report.attempt { try TavilySearch.forget(); revision += 1 } }
            }
        } else {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                HStack(spacing: RickSpacing.sm) {
                    SecureField(String(localized: "Tavily API key"), text: $key).rickField().onSubmit(save)
                    Button("Save", action: save).disabled(key.allSatisfy(\.isWhitespace))
                }
                Text("With a key, search words go to Tavily (tavily.com) under its terms, on your account. Each search uses one Tavily credit. Your key stays in your Keychain.").settingsFootnote()
            }
        }
    }

    private func save() {
        guard !key.allSatisfy(\.isWhitespace) else { return }
        report.attempt {
            try TavilySearch.save(key)
            key = ""
            revision += 1
        }
    }
}
