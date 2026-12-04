import AppKit
import RChat
import RHome
import RStore
import SwiftUI

/// Where a routine stands when it needs a look. On, Off and Done are the switch and the next line, so they are not here.
enum RoutineAttention: Equatable {
    case broken, needsApproval, waitingForMac, newFile, managed

    init?(_ routine: Routine) {
        guard let file = routine.file else {
            if routine.isManaged { self = .managed } else { return nil }
            return
        }
        if file.summary.isBroken { self = .broken }
        else if file.summary.needsApproval { self = .needsApproval }
        else if file.proposalPending { self = .waitingForMac }
        else if routine.isLive, !routine.enabled, routine.lastRun == nil { self = .newFile }
        else { return nil }
    }

    var title: LocalizedStringKey {
        switch self {
        case .broken: "Broken"
        case .needsApproval: "Needs approval"
        case .waitingForMac: "Waiting for your Mac"
        case .newFile: "New file, switch on to start"
        case .managed: "Managed by Rick"
        }
    }

    var tone: RickTone {
        switch self {
        case .broken: .error
        case .needsApproval: .warning
        case .waitingForMac, .newFile, .managed: .neutral
        }
    }

    var symbol: String {
        switch self {
        case .broken: "exclamationmark.triangle.fill"
        case .needsApproval: "hand.raised.fill"
        case .waitingForMac: "macbook"
        case .newFile: "doc.badge.plus"
        case .managed: "gearshape"
        }
    }
}

/// What a change request to Rick says, and the way to put it in the one chat's composer.
enum RoutineAsk {
    static func change(_ routine: Routine) -> String {
        String(localized: "Change my routine \"\(routine.name)\" (id \(routine.id)): ", comment: "Starts a message to Rick asking for a change to a routine; the person finishes it. The arguments are the routine's name and id")
    }

    @MainActor static func open(_ text: String) async {
        guard let services = try? await RickRuntime.shared.ready() else { return }
        services.manager.openChat()
        services.chat.startConversation(asking: text)
    }
}

/// A line with a glyph, in a tone's color. The text is a runtime string, so it is shown as it is.
private struct Note: View {
    let text: String
    var tone = RickTone.neutral
    var symbol: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xxs) {
            Image(systemName: symbol ?? tone.symbol).accessibilityHidden(true)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }.font(.rickCaption).foregroundStyle(tone.color)
    }
}

/// Text cut to a few lines, with a toggle when there is more. `collapsed` is what shows while closed, `full` what opens.
private struct ExpandableText: View {
    let collapsed: String
    let full: String
    var mono = false
    private static let lines = 4, glance = 160
    @State private var open = false

    private var hasMore: Bool { full != collapsed || full.count > Self.glance || full.lazy.filter(\.isNewline).count >= Self.lines }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            Text(verbatim: open ? full : collapsed).font(mono ? .rickMono : .rickCaption)
                .lineLimit(open ? nil : Self.lines).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if hasMore { Button(open ? "Show less" : "Show more") { open.toggle() }.buttonStyle(.rick(.ghost, size: .bare)).font(.rickFootnote) }
        }
    }
}

/// A routine that is a file or is managed by Rick, read-only: when it runs, what it does, its limits and where its file is.
/// What changes it is the file, which the person edits or asks Rick to change; the buttons for that are `RoutineFileActions`.
struct RoutineDefinition: View {
    let routine: Routine
    let model: RoutinesModel
    let home: RickHome
    @State private var commands: [String] = []
    @State private var modified: Date?

    private var file: RoutineFileRef? { routine.file }
    private var broken: Bool { file?.summary.isBroken == true }
    /// A routine the phone proposed has no cached summary until the Mac has written its file, so the row's own fields speak until then.
    private var summary: RoutineFileSummary? { file?.summary.scheduleText.isEmpty == false || broken ? file?.summary : nil }
    private var zone: TimeZone { routine.timeZone(system: .autoupdatingCurrent) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            if let attention = RoutineAttention(routine) { StatusLabel(text: attention.title, tone: attention.tone, symbol: attention.symbol) }
            if let file {
                if file.summary.needsApproval { Note(text: approvalNeeded, tone: .warning) }
                if file.proposalPending { Note(text: String(localized: "A change from your iPhone is waiting to be saved to the file."), symbol: "iphone") }
                if let failure = file.proposalError { Note(text: failure, tone: .error) }
            }
            if broken { problems } else {
                when
                does
                limits
            }
            if let file, !file.path.isEmpty { fileLines(file) }
        }
        .task(id: file?.hash) {
            commands = await model.shellCommands(of: routine)
            modified = file.flatMap { RoutineFileLocation.url($0, in: home) }.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        }
    }

    private var approvalNeeded: String {
        (file?.summary.shellCount ?? 0) > 0
            ? String(localized: "Not approved yet. Its shell commands run only after you approve this version of the file.", comment: "A routine file's shell steps wait for the person's approval")
            : String(localized: "Not approved yet. The actions it allows start only after you approve this version of the file.", comment: "A routine file's allow list waits for the person's approval")
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            RickSectionHeader(title: title)
            content()
        }
    }

    private func fact(_ title: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.hair) {
            Text(title).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            Text(verbatim: value).font(.rickCaption).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    private var problems: some View {
        section("What is wrong") {
            ForEach(Array((file?.summary.issues ?? []).enumerated()), id: \.offset) { _, issue in
                Note(text: issue.line.map { String(localized: "Line \($0): \(issue.message)", comment: "A problem in a routine file; the arguments are the line number and what is wrong") } ?? issue.message, tone: .error)
            }
            Text("It does not run until the file is fixed. Edit it, or ask Rick to fix it.").settingsFootnote()
        }
    }

    private var when: some View {
        section("When") {
            fact("Runs", summary?.scheduleText ?? routine.schedule.summary(in: zone))
            if case .cron(let expression) = routine.schedule { fact("Cron", expression.text) }
            if let trigger = summary?.triggerText ?? routine.check.map({ String(localized: "Runs only \($0.summary)", comment: "A routine's quiet check; the argument is a phrase such as when mail changes") }) { fact("Trigger", trigger) }
            fact("If Rick was off", summary?.missedText ?? (routine.missed == .run ? String(localized: "Runs once when it is back") : String(localized: "Skips the missed runs")))
            if routine.enabled, routine.isLive, let next = RoutinesModel.preview(routine.schedule, in: zone) { Text(next).settingsFootnote(.rickTextSecondary) }
        }
    }

    private var does: some View {
        section("What it does") {
            if let tasks = summary?.heartbeatTasks, !tasks.isEmpty {
                ForEach(tasks, id: \.self) { task in Label { Text(verbatim: task).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "waveform.path.ecg") }.font(.rickCaption) }
                Text("Waits for this Mac, and wakes it from sleep when the helper is approved.").settingsFootnote()
            }
            let prompt = routine.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !prompt.isEmpty { ExpandableText(collapsed: summary?.promptPreview ?? String(prompt.prefix(240)), full: prompt) }
            if let steps = summary?.steps, !steps.isEmpty {
                LazyVStack(alignment: .leading, spacing: RickSpacing.xs) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xs) {
                            Image(systemName: Self.symbol(step.kind)).foregroundStyle(Color.rickTextSecondary).accessibilityHidden(true)
                            Text(verbatim: "\(index + 1). \(step.line)").lineLimit(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }.font(.rickCaption)
                    }
                }
            }
            if let summary, summary.shellCount > 0 || summary.needsApproval { shell(summary) }
        }
    }

    private static func symbol(_ kind: String) -> String {
        switch kind {
        case "run": "terminal"
        case "llm": "sparkles"
        case "approval": "hand.raised"
        default: "wrench.and.screwdriver"
        }
    }

    @ViewBuilder private func shell(_ summary: RoutineFileSummary) -> some View {
        if summary.needsApproval {
            Note(text: String(localized: "Not approved yet", comment: "Shell steps of a routine file nobody approved"), tone: .warning)
        } else {
            Note(text: String(localized: "Shell commands approved for this version: \(summary.shellCount)", comment: "A routine file's shell steps were approved; the argument is how many"), tone: .success)
        }
        ForEach(Array(commands.enumerated()), id: \.offset) { _, command in
            ExpandableText(collapsed: command, full: command, mono: true)
                .padding(RickSpacing.xs).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).strokeBorder(Color.rickStroke))
        }
    }

    private var limits: some View {
        let lines = summary?.limits ?? managedLimits
        return section("Limits") {
            if lines.isEmpty { Text("No limits set.").settingsFootnote() }
            ForEach(lines, id: \.self) { Text(verbatim: $0).font(.rickCaption).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private var managedLimits: [String] {
        let options = routine.options
        var lines = [String(localized: "Runs on \(options.location.title)"), String(localized: "Tells you: \(options.notify.title)")]
        if let minutes = options.minutes { lines.append(String(localized: "Up to \(minutes) min a run", comment: "A routine's time limit")) }
        if let tokens = options.tokens { lines.append(String(localized: "Up to \(tokens.formatted()) tokens a run")) }
        if let model = options.model { lines.append(String(localized: "Model: \(model)")) }
        if options.retries > 0 { lines.append(String(localized: "Retries after a failure: \(options.retries)")) }
        return lines
    }

    private func fileLines(_ file: RoutineFileRef) -> some View {
        section("File") {
            Text(verbatim: file.summary.displayPath).font(.rickCaption).lineLimit(1).truncationMode(.middle).help(file.summary.displayPath).textSelection(.enabled)
            HStack(spacing: RickSpacing.sm) {
                Text(verbatim: String(localized: "Version \(String(file.hash.prefix(8)))", comment: "The first characters of a routine file's hash"))
                if let modified { Text("Changed \(modified.formatted(date: .abbreviated, time: .shortened))") }
            }.settingsFootnote()
        }
    }
}

enum RoutineFileLocation {
    /// The file a cached path names, or nil when it would leave the Rick folder.
    static func url(_ file: RoutineFileRef, in home: RickHome) -> URL? {
        let root = home.root.standardizedFileURL, url = root.appendingPathComponent(file.path).standardizedFileURL
        return url.path.hasPrefix(root.path + "/") ? url : nil
    }
}

/// What can be done with a routine file or a managed routine besides the switch: approve it, ask Rick to change it, and open or reveal the file.
struct RoutineFileActions: View {
    let routine: Routine
    let model: RoutinesModel
    let home: RickHome

    private var url: URL? { routine.file.flatMap { RoutineFileLocation.url($0, in: home) } }

    var body: some View {
        if routine.file?.summary.needsApproval == true {
            Button("Review and approve") { Task { await model.approve(routine) } }.buttonStyle(.rick(.primary)).accessibilityHint("Shows what this version of the file will run, for you to approve")
        }
        if routine.file != nil {
            Button("Ask Rick to change") { Task { await RoutineAsk.open(RoutineAsk.change(routine)) } }.accessibilityHint("Starts a message about this routine in the chat")
        }
        if let url {
            Menu("File") {
                Button("Open in editor", systemImage: "square.and.pencil") { NSWorkspace.shared.open(url) }
                Button("Reveal in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                Button("Copy path", systemImage: "doc.on.doc") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url.path, forType: .string) }
            }
            .menuStyle(.button).fixedSize()
        }
    }
}
