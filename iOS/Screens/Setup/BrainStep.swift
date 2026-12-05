import RDesign
import RModels
import SwiftUI

/// The model, its key and a test that it answers, all inline. Nothing is picked for the person: the menu starts on Choose.
struct BrainStep: View {
    @Binding var check: ModelCheck
    @Environment(AppModel.self) private var app
    @State private var key = ""
    @State private var saving = false
    @State private var replacing = false
    @State private var problem: String?
    @State private var retries = 0

    /// What decides whether a test is worth running, so a new pick, key or retry starts one and nothing else does.
    private struct Trigger: Equatable {
        let setting: String?
        let key: SettingsModel.APIKeyState
        let retries: Int
    }

    private var settings: SettingsModel { app.settings }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "Model")
                picker
            }
            if let provider = settings.selectedProvider {
                if provider.keyRequired { keySection(provider) }
                testResult
                Text(verbatim: Self.privacy(company: provider.company)).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
        }
        .task(id: Trigger(setting: settings.selectedSetting, key: settings.apiKeyState, retries: retries)) { await test() }
    }

    static func privacy(company: String) -> String {
        String(localized: "Chats, memory, reminders and watches sync through your own iCloud. Rick sends your messages to \(company) to answer, and only with your OK.")
    }

    // MARK: model

    private var picker: some View {
        Menu {
            ForEach(CloudProvider.allCases.filter { $0 != .custom && !$0.models.isEmpty }) { provider in
                Menu(provider.company) {
                    Picker(selection: Binding(get: { settings.selectedSetting ?? "" }, set: { settings.selectModel($0) })) {
                        ForEach(provider.models, id: \.self) { Text(verbatim: $0).tag(provider.setting(for: $0)) }
                    } label: { EmptyView() }
                }
            }
        } label: {
            LabeledContent {
                (settings.modelName.isEmpty ? Text("Choose") : Text(verbatim: settings.modelName)).foregroundStyle(Color.rickAccent).multilineTextAlignment(.trailing)
            } label: {
                Text("Model").foregroundStyle(Color.rickTextPrimary)
            }
            .font(.rickBody)
            .frame(minHeight: RickSize.hitTarget)
            .rickCard(.tile)
            .contentShape(Rectangle())
        }
        .accessibilityHint(Text("Changes the model Rick answers with"))
    }

    // MARK: key

    @ViewBuilder
    private func keySection(_ provider: CloudProvider) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "\(provider.company) key")
            if settings.apiKeyState != .missing, !replacing {
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Label { Text(settings.apiKeyState.title) } icon: { Image(systemName: RickTone.success.symbol).foregroundStyle(Color.rickSuccess) }
                        .font(.rickRow)
                    Spacer(minLength: RickSpacing.sm)
                    Button { replacing = true } label: { Text("Replace").frame(minHeight: RickSize.hitTarget) }.buttonStyle(.rick(.ghost, size: .compact)).foregroundStyle(Color.rickLink)
                }
                .rickCard(.tile)
            } else {
                entry(provider)
            }
        }
    }

    private func entry(_ provider: CloudProvider) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            SecureField("Key", text: $key)
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.rickBody)
                .frame(minHeight: RickSize.hitTarget)
                .rickCard(.tile)
                .disabled(saving)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { paste; save(provider, fill: false) }
                VStack(spacing: RickSpacing.sm) { save(provider, fill: true); paste }
            }
            Text("It stays in your Keychain. Saving it also lets Rick send your messages to \(provider.company) to answer.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            if let problem { Label { Text(verbatim: problem) } icon: { Image(systemName: RickTone.error.symbol) }.font(.rickFootnote).foregroundStyle(Color.rickError) }
        }
    }

    private var paste: some View {
        PasteButton(payloadType: String.self) { key = $0.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? key }
            .labelStyle(.titleAndIcon)
            .disabled(saving)
    }

    private func save(_ provider: CloudProvider, fill: Bool) -> some View {
        Button {
            saving = true
            Task {
                do {
                    try await settings.setAPIKey(key, provider: provider)
                    key = ""
                    problem = nil
                    replacing = false
                } catch { problem = error.localizedDescription }
                saving = false
            }
        } label: {
            HStack(spacing: RickSpacing.xs) {
                if saving { ProgressView().tint(Color.rickOnAccent) }
                Text("Save key")
            }
            .frame(maxWidth: fill ? .infinity : nil, minHeight: RickSize.hitTarget)
        }
        .buttonStyle(.rick(.primary))
        .disabled(saving || key.allSatisfy(\.isWhitespace))
    }

    // MARK: test

    @ViewBuilder
    private var testResult: some View {
        switch check {
        case .untested:
            if settings.canRunTurn { EmptyView() } else {
                Text("Continue opens once your model answers a short test. A failed test says why, such as a rejected key, no network or a rate limit.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
        case .testing:
            HStack(spacing: RickSpacing.sm) {
                ProgressView()
                Text("Checking that \(settings.modelName) answers…").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            }
        case .passed:
            Label("It answered.", systemImage: RickTone.success.symbol).font(.rickRowEmphasis).foregroundStyle(Color.rickSuccess)
        case .failed(let failure):
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                Label { Text(verbatim: failure.message) } icon: { Image(systemName: RickTone.error.symbol) }.font(.rickCaption).foregroundStyle(Color.rickError)
                Button { retries += 1 } label: { Text("Test again").frame(minHeight: RickSize.hitTarget) }.buttonStyle(.rick(.secondary))
            }
        }
    }

    private func test() async {
        guard settings.canRunTurn, let services = try? await AppEnvironment.shared.services() else {
            check = .untested
            return
        }
        check = .testing
        let failure = await ModelProbe.failure(of: services.settings.value)
        guard !Task.isCancelled else { return }
        check = failure.map(ModelCheck.failed) ?? .passed
    }
}
