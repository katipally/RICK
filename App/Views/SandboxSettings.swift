import AppKit
import RChat
import RHome
import RSandbox
import SwiftUI

extension RickCore {
    func setSandboxEnabled(_ enabled: Bool) throws { try settingsFile.update { $0.sandboxEnabled = enabled } }
    func setSandboxKeepVMs(_ keep: Bool) throws { try settingsFile.update { $0.sandboxKeepVMs = keep } }
    func setSandboxMaxVMs(_ count: Int) throws { try settingsFile.update { $0.sandboxMaxVMs = min(max(count, 1), 2) } }

    func setSandboxImage(_ image: String) throws {
        guard !image.isEmpty else { throw ChatError.invalidRequest("Enter an image name such as \(RickSettings().sandboxImage).") }
        try settingsFile.update { $0.sandboxImage = image }
    }

    func setSandboxLumeURL(_ address: String) throws {
        var settings = RickSettings()
        settings.sandboxLumeURL = address
        guard SandboxConfig(settings).lumeBaseURL != nil else { throw ChatError.invalidRequest("The lume address must be http on this Mac, such as \(RickSettings().sandboxLumeURL).") }
        try settingsFile.update { $0.sandboxLumeURL = address }
    }

    func setSandboxSharedFolder(_ path: String?) throws { try settingsFile.update { $0.sandboxSharedFolder = path } }
}

/// Throwaway macOS VMs for delegated tasks: the switch, what the sandbox is doing now, and the few choices that govern it.
struct SandboxSettingsView: View {
    /// The documented installer from lume's README. Rick shows it and never runs it.
    private static let installCommand = #"/bin/bash -c "$(curl -fsSL https://cua.ai/lume/install.sh)""#
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var status: SandboxStatus?
    @State private var confirmDiscard = false

    private var settings: RickSettings { core.settingsFile.value }

    var body: some View {
        SettingsSection("Sandbox") {
            SettingsToggle("Run risky or long tasks in a sandbox",
                           footnote: "Delegated tasks that are long, install software or run beside other work run in a throwaway macOS virtual machine, so nothing they do reaches your accounts or files. Needs lume, a one-time image download of about 30 to 50 GB, and runs at most 2 VMs at once. Turning this on also lets Rick start lume when it is not running.",
                           isOn: Binding(get: { settings.sandboxEnabled }, set: { value in report.attempt { try core.setSandboxEnabled(value) } }))
            statusLines
            if settings.sandboxEnabled { options }
        }
        .task(id: SandboxConfig(settings)) {
            while !Task.isCancelled {
                status = await core.sandbox.status()
                if case .downloading = status?.image { try? await Task.sleep(for: .seconds(2)) } else { try? await Task.sleep(for: .seconds(5)) }
            }
        }
        .confirmationDialog("Delete the kept VMs?", isPresented: $confirmDiscard) {
            Button("Delete \(status?.kept.count ?? 0) kept VMs", role: .destructive) { discardKept() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("They are removed from this Mac and cannot be brought back.") }
    }

    @ViewBuilder private var statusLines: some View {
        if let status {
            if !status.lumeInstalled && !status.lumeRunning {
                StatusLabel(text: "lume is not installed.", tone: .warning)
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    Text("Install it in Terminal, then come back here:").settingsFootnote(.rickTextSecondary)
                    HStack(spacing: RickSpacing.sm) {
                        Text(Self.installCommand).font(.rickMono).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(Self.installCommand, forType: .string) } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.rick(.ghost, size: .bare)).help("Copy the install command").accessibilityLabel("Copy the install command")
                    }
                    .rickCard(padding: RickSpacing.sm, radius: RickRadius.control)
                }
            } else {
                StatusLabel(text: status.lumeRunning ? "lume is running." : "lume is installed. Rick starts it when a task needs it.", tone: status.lumeRunning ? .success : .neutral)
            }
            imageLine(status.image)
            if !status.running.isEmpty {
                StatusLabel(text: "Running: \(status.running.joined(separator: ", "))\(status.waiting > 0 ? " (\(status.waiting) waiting for a slot)" : "")", symbol: "desktopcomputer")
            }
        } else {
            HStack(spacing: RickSpacing.xs) { ProgressView().controlSize(.small); Text("Checking the sandbox…").settingsFootnote() }
        }
    }

    @ViewBuilder private func imageLine(_ image: SandboxStatus.Image) -> some View {
        switch image {
        case .ready: StatusLabel(text: "The base image is ready.", tone: .success)
        case .missing: StatusLabel(text: "The base image is not downloaded yet.", tone: .neutral)
        case .failed(let reason): StatusLabel(text: "\(reason)", tone: .error)
        case .downloading(let percent):
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                StatusLabel(text: percent.map { "Downloading the base image: \(Int($0))%" } ?? "Downloading the base image…", symbol: "arrow.down.circle")
                if let percent { ProgressView(value: min(max(percent, 0), 100), total: 100) } else { ProgressView().controlSize(.small) }
            }
        }
    }

    private var downloadTitle: LocalizedStringKey {
        switch status?.image {
        case .downloading: "Downloading…"
        case .ready: "Image ready"
        case .failed: "Try again"
        default: "Download image"
        }
    }

    private var canPrepare: Bool {
        guard let status, status.lumeInstalled || status.lumeRunning else { return false }
        switch status.image {
        case .missing, .failed: return true
        case .downloading, .ready: return false
        }
    }

    @ViewBuilder private var options: some View {
        Button(downloadTitle) { Task { await core.sandbox.prepare() } }.disabled(!canPrepare).font(.rickCaption)
        CommitField(title: "Base image", footnote: "A lume image such as ghcr.io/trycua/macos:26. Changing it downloads that image next.", prompt: RickSettings().sandboxImage, saved: settings.sandboxImage) { value in
            report.attempt { try core.setSandboxImage(value) }
        }
        SettingsRow("Most VMs at once", footnote: "Apple's license allows 2. Further tasks wait for a free slot.") {
            RickStepper(label: "Most VMs at once", value: Binding(get: { min(max(settings.sandboxMaxVMs, 1), 2) }, set: { value in report.attempt { try core.setSandboxMaxVMs(value) } }), range: 1...2)
        }
        SettingsToggle("Keep each task's VM when it ends",
                       footnote: "A kept VM stays on this Mac, stopped, so you can look at what the task left. It uses disk until you delete it.",
                       isOn: Binding(get: { settings.sandboxKeepVMs }, set: { value in report.attempt { try core.setSandboxKeepVMs(value) } }))
        if let kept = status?.kept, !kept.isEmpty {
            SettingsRow("\(kept.count) kept VMs") { Button("Discard kept VMs", role: .destructive) { confirmDiscard = true }.font(.rickCaption) }
        }
        CommitField(title: "lume address", footnote: "Where lume answers. Only this Mac is accepted.", prompt: RickSettings().sandboxLumeURL, saved: settings.sandboxLumeURL) { value in
            report.attempt { try core.setSandboxLumeURL(value) }
        }
        sharedFolder
    }

    private var sharedFolder: some View {
        SettingsRow("Shared folder",
                    footnote: settings.sandboxSharedFolder.map { "\($0)\nTasks in a VM can read this folder and cannot change it. Share nothing sensitive: a task can send what it reads to the internet." }
                        ?? "Optional. One folder on this Mac that tasks in a VM can read but not change.") {
            HStack(spacing: RickSpacing.xs) {
                Button(settings.sandboxSharedFolder == nil ? "Choose…" : "Change…", action: chooseFolder)
                if settings.sandboxSharedFolder != nil { Button("Remove") { report.attempt { try core.setSandboxSharedFolder(nil) } } }
            }.font(.rickCaption)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a folder to share with sandbox VMs, read-only.")
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in report.attempt { try core.setSandboxSharedFolder(url.path) } }
        }
    }

    private func discardKept() {
        let names = status?.kept ?? []
        report.perform {
            for name in names { try await core.sandbox.discardKept(name) }
            status = await core.sandbox.status()
        }
    }
}

/// A text setting saved when the field is submitted or loses focus, so a half-typed value is never applied.
private struct CommitField: View {
    let title: LocalizedStringKey
    let footnote: LocalizedStringKey
    let prompt: String
    let saved: String
    let commit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text(title).font(.rickBody).foregroundStyle(Color.rickTextPrimary)
            TextField(title, text: $text, prompt: Text(prompt)).rickField().autocorrectionDisabled().focused($focused).onSubmit(save)
            Text(footnote).settingsFootnote()
        }
        .onChange(of: focused) { if !focused { save() } }
        .onChange(of: saved, initial: true) { if !focused { text = saved } }
    }

    private func save() {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value != saved { commit(value) }
    }
}
