import RDesign
import RModels
import RPhone
import RSync
import SwiftUI
import UIKit

/// What the person can change on this iPhone, and the state of what syncs. Every row is backed by `SettingsModel`, `SyncModel` or the Mac's presence.
struct SettingsScreen: View {
    @Environment(AppModel.self) private var app
    @State private var syncing = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var swatch = RickSize.hitTarget

    /// The list's own side inset, kept when a row drops its vertical inset so its whole height is the tap target.
    private static let rowInset: CGFloat = 20

    var body: some View {
        @Bindable var settings = app.settings
        ScrollViewReader { proxy in
            List {
                modelSection
                Section { appearance(settings: $settings.appearance); accent(settings: $settings.accent) } header: { header("Appearance") }
                    .listRowBackground(Color.rickSurface)
                    .id(AppModel.SettingsSection.appearance)
                VoiceSettingsSection()
                NotificationsSettingsSection()
                Section {
                    NavigationLink { WhatRickCanSeeScreen() } label: { Label("What Rick can see", systemImage: "eye") }
                } footer: {
                    Text("Calendar, location, contacts, health and more, each off until you turn it on.")
                }
                .listRowBackground(Color.rickSurface)
                devicesSection
                BrowserDataSection()
                Section { Text(privacy).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) } header: { header("Privacy") }
                    .listRowBackground(Color.rickSurface)
                Section { LabeledContent("Version") { Text(verbatim: Self.version) } } header: { header("About") }
                    .listRowBackground(Color.rickSurface)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .readableColumn()
            .background(Color.rickSolid)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .sensoryFeedback(RickHaptic.selection, trigger: settings.accent)
            .sensoryFeedback(RickHaptic.selection, trigger: settings.appearance)
            .task { await app.settings.refresh() }
            .onChange(of: app.settingsSection, initial: true) { _, section in
                guard let section else { return }
                app.settingsSection = nil
                withAnimation { proxy.scrollTo(section, anchor: .top) }
            }
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View { RickSectionHeader(title: title).textCase(nil) }

    // MARK: model

    private var modelSection: some View {
        let settings = app.settings
        return Section {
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
                    (settings.modelName.isEmpty ? Text("Choose") : Text(verbatim: settings.modelName)).foregroundStyle(Color.rickAccent).multilineTextAlignment(.leading)
                } label: {
                    Text("Model").foregroundStyle(Color.rickTextPrimary)
                }
                .font(.rickBody)
                .padding(.vertical, typeSize.isAccessibilitySize ? RickSpacing.md : 0)
                .frame(minHeight: RickSize.hitTarget + RickSpacing.sm)
                .contentShape(Rectangle())
            }
            .listRowInsets(EdgeInsets(top: 0, leading: Self.rowInset, bottom: 0, trailing: Self.rowInset))
            .accessibilityHint(Text("Changes the model Rick answers with"))
            if let provider = settings.selectedProvider {
                APIKeyEntry(provider: provider)
            }
            LabeledContent("Used today") { Text("\(settings.usageToday) tokens") }
        } header: { header("Model") } footer: {
            if settings.selectedProvider == nil { Text("Pick a model to add its key.") }
        }
        .listRowBackground(Color.rickSurface)
        .id(AppModel.SettingsSection.model)
    }

    // MARK: appearance

    /// Segments stop scaling with text, so at accessibility sizes the same choices become a list of rows with a checkmark.
    @ViewBuilder
    private func appearance(settings: Binding<AppearanceChoice>) -> some View {
        let choices = Picker("Appearance", selection: settings) {
            ForEach(AppearanceChoice.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        if typeSize.isAccessibilitySize { choices.pickerStyle(.inline) } else { choices.pickerStyle(.segmented) }
    }

    private func accent(settings: Binding<AccentChoice>) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            LabeledContent("Accent") { Text(settings.wrappedValue.title) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: swatch), spacing: RickSpacing.md)], alignment: .leading, spacing: RickSpacing.md) {
                ForEach(AccentChoice.allCases) { choice in
                    let selected = settings.wrappedValue == choice
                    Button { settings.wrappedValue = choice } label: {
                        Circle()
                            .fill(choice.color ?? Color.rickAccent)
                            .frame(width: swatch, height: swatch)
                            .overlay { if selected { Image(systemName: "checkmark").font(.rickRowEmphasis).foregroundStyle(Color.rickOnAccent) } }
                            .overlay { Circle().strokeBorder(Color.rickStroke, lineWidth: RickSize.hairline) }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(choice.title))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    // MARK: devices and sync

    private var devicesSection: some View {
        let look = app.sync.look
        return Section {
            LabeledContent("This device") { Text(verbatim: UIDevice.current.localizedModel) }
            macRow
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Label(look.title, systemImage: look.symbol).foregroundStyle(look.tone.color)
                if let date = app.sync.lastSynced { HStack(spacing: RickSpacing.xxs) { Text("Last synced"); RelativeTimeText(date: date) }.font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            }
            .accessibilityElement(children: .combine)
            Button {
                syncing = true
                Task {
                    await app.sync.fetchNow()
                    syncing = false
                }
            } label: {
                Text("Sync now").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .disabled(syncing || !app.sync.canFetch)
        } header: { header("Devices and sync") }
        .listRowBackground(Color.rickSurface)
        .id(AppModel.SettingsSection.devices)
    }

    @ViewBuilder
    private var macRow: some View {
        if let mac = app.work.mac {
            let look = mac.look
            Button { app.sheet = .yourMac } label: {
                HStack(spacing: RickSpacing.sm) {
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text(verbatim: mac.name).font(.rickBody).foregroundStyle(Color.rickTextPrimary)
                        Label(look.title, systemImage: look.symbol).font(.rickCaption).foregroundStyle(look.tone.color)
                    }
                    Spacer(minLength: RickSpacing.sm)
                    RickChevron(open: false)
                }
                .frame(minHeight: RickSize.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Opens your Mac"))
        } else {
            Button { app.sheet = .yourMac } label: {
                LabeledContent("Your Mac") { HStack(spacing: RickSpacing.sm) { Text("None seen yet"); RickChevron(open: false) } }
                    .frame(minHeight: RickSize.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Opens your Mac"))
        }
    }

    // MARK: about

    private var privacy: LocalizedStringKey {
        if let company = app.settings.selectedProvider?.company { "Chats, memory and routines sync through your own iCloud. Rick sends your messages to \(company) to answer, and only with your OK." }
        else { "Chats, memory and routines sync through your own iCloud." }
    }

    private static let version: String = {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "", build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }()
}

/// The key row for one provider: whether a key is saved and where, and a way to enter one. The key is typed into a secure field, goes to the Keychain through the model and is never shown again.
struct APIKeyEntry: View {
    let provider: CloudProvider
    @Environment(AppModel.self) private var app
    @State private var entering = false
    @State private var key = ""
    @State private var saving: String?
    @State private var confirmingRemove = false
    @State private var removing = false
    @State private var problem: String?

    var body: some View {
        let state = app.settings.apiKeyState
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            LabeledContent { Text(state.title) } label: { Text("\(provider.company) key") }
            Button { entering = true } label: {
                (state == .missing ? Text("Add key") : Text("Replace key")).frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .disabled(saving != nil || removing)
            if state != .missing {
                Button(role: .destructive) { confirmingRemove = true } label: {
                    Text("Remove key").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                }
                .buttonStyle(.rick(.destructive))
                .disabled(saving != nil || removing)
            }
            if let problem { Label { Text(verbatim: problem) } icon: { Image(systemName: RickTone.error.symbol) }.font(.rickFootnote).foregroundStyle(Color.rickError) }
        }
        .alert("Add your \(provider.company) key", isPresented: $entering) {
            SecureField("Key", text: $key).textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
            Button("Save") { saving = key; key = "" }.disabled(saving != nil)
            Button("Cancel", role: .cancel) { key = "" }
        } message: {
            Text("It stays in your Keychain. Saving it also lets Rick send your messages to \(provider.company) to answer.")
        }
        .confirmationDialog("Remove your \(provider.company) key?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Remove key", role: .destructive) { removing = true }
            Button("Keep it", role: .cancel) {}
        } message: {
            Text("It is removed from your Mac too, because keys sync through iCloud Keychain. Rick stops sending your messages to \(provider.company).")
        }
        .sensoryFeedback(RickHaptic.error, trigger: problem) { _, new in new != nil }
        .task(id: removing) {
            guard removing else { return }
            do {
                try await app.settings.removeAPIKey(provider: provider)
                problem = nil
            } catch { problem = error.localizedDescription }
            removing = false
        }
        .task(id: saving) {
            guard let pending = saving else { return }
            do {
                try await app.settings.setAPIKey(pending, provider: provider)
                problem = nil
            } catch { problem = error.localizedDescription }
            saving = nil
        }
    }
}

extension SettingsModel {
    /// `provider:model` of the picked model, the form `selectModel` takes.
    var selectedSetting: String? { selectedProvider.map { $0.setting(for: modelName) } }
}

extension CloudProvider {
    func setting(for model: String) -> String { "\(rawValue):\(model)" }
}

extension SettingsModel.APIKeyState {
    @MainActor var title: LocalizedStringKey {
        switch self {
        case .missing: "Not added"
        case .present(synced: true): "Saved, synced through iCloud Keychain"
        case .present(synced: false): "Saved on this \(UIDevice.current.localizedModel) only"
        }
    }
}
