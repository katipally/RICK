import RDesign
import RStore
import SwiftUI

/// A routine that is a file or is managed by Rick, read-only, as the sections of a list: when it runs, what it does, its limits and where its file is.
/// What changes it is the file on the Mac, which the person edits there or asks Rick to change. It reads only the synced summary, so it shows as it is while the phone is offline.
struct RoutineDefinitionSections: View {
    let routine: Routine
    /// The file's shell commands exactly as written, read from its synced text.
    let commands: [String]
    @Binding var enabled: Bool

    private var file: RoutineFileRef? { routine.file }
    /// A routine the phone proposed has no cached summary until the Mac has written its file, so the row's own fields speak until then.
    private var summary: RoutineFileSummary? { file?.summary.scheduleText.isEmpty == false || file?.summary.isBroken == true ? file?.summary : nil }
    private var zone: TimeZone { routine.timeZone(system: .autoupdatingCurrent) }

    var body: some View {
        overview
        if file?.summary.isBroken == true { problems } else {
            does
            limits
            allowed
        }
        if let file, !file.path.isEmpty { fileSection(file) }
    }

    private func fact(_ title: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            Text(title).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            Text(verbatim: value).font(.rickCaption).foregroundStyle(Color.rickTextPrimary).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String, tone: RickTone, symbol: String? = nil) -> some View {
        Label { Text(verbatim: text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: symbol ?? tone.symbol) }
            .font(.rickCaption).foregroundStyle(tone.color)
    }

    private func header(_ title: LocalizedStringKey) -> some View { RickSectionHeader(title: title).textCase(nil) }

    /// The next three times, from the stored next time on. O(3).
    private var coming: [Date] {
        guard routine.enabled, routine.isLive else { return [] }
        var times = routine.nextAt.map { [$0] } ?? []
        while times.count < 3, let last = times.last, let next = routine.schedule.next(after: last, in: zone) { times.append(next) }
        return times
    }

    private var overview: some View {
        Section {
            if let attention = RoutineAttention(routine) { Label { Text(attention.title) } icon: { Image(systemName: attention.symbol) }.font(.rickCaptionMedium).foregroundStyle(attention.tone.color) }
            if let file {
                if file.summary.needsApproval { note(String(localized: "Not approved yet. Approve this version on your Mac, where it can show you what it will run."), tone: .warning) }
                if file.proposalPending { note(String(localized: "Waiting for your Mac to save your change."), tone: .neutral, symbol: "macbook") }
                if let failure = file.proposalError { note(failure, tone: .error) }
            }
            if file?.summary.isBroken != true {
                fact("Runs", summary?.scheduleText ?? routine.schedule.summary(in: zone))
                if case .cron(let expression) = routine.schedule { fact("Cron", expression.text) }
                if let trigger = summary?.triggerText ?? routine.check.map({ String(localized: "Runs only \($0.summary)", comment: "A routine's quiet check; the argument is a phrase such as when mail changes") }) { fact("Trigger", trigger) }
                fact("If Rick was off", summary?.missedText ?? (routine.missed == .run ? String(localized: "Runs once when it is back") : String(localized: "Skips the missed runs")))
                if !coming.isEmpty {
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text("Next times").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                        ForEach(coming, id: \.self) { Text(verbatim: $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: zone))).font(.rickCaption) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if routine.isLive, file?.summary.isBroken != true {
                Toggle("On", isOn: $enabled).tint(Color.rickAccent)
            }
        }
        .listRowBackground(Color.rickSurface)
    }

    private var problems: some View {
        Section {
            ForEach(Array((file?.summary.issues ?? []).enumerated()), id: \.offset) { _, issue in
                note(issue.line.map { String(localized: "Line \($0): \(issue.message)", comment: "A problem in a routine file; the arguments are the line number and what is wrong") } ?? issue.message, tone: .error)
            }
            Text("It does not run until the file is fixed. Fix it on your Mac, or ask Rick to fix it.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
        } header: { header("What is wrong") }
            .listRowBackground(Color.rickSurface)
    }

    private var does: some View {
        Section {
            if let tasks = summary?.heartbeatTasks, !tasks.isEmpty {
                ForEach(tasks, id: \.self) { task in Label { Text(verbatim: task).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "waveform.path.ecg") }.font(.rickCaption) }
                Text("It runs on your Mac and may wake it from sleep.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
            let prompt = routine.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !prompt.isEmpty { ExpandableText(collapsed: summary?.promptPreview ?? String(prompt.prefix(240)), full: prompt) }
            if let steps = summary?.steps {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    Label { Text(verbatim: "\(index + 1). \(step.line)").lineLimit(3).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: Self.symbol(step.kind)).foregroundStyle(Color.rickTextSecondary) }
                        .font(.rickCaption)
                }
            }
            if let summary, summary.shellCount > 0 || summary.needsApproval {
                if summary.needsApproval {
                    note(String(localized: "Not approved yet", comment: "Shell steps of a routine file nobody approved"), tone: .warning)
                } else {
                    note(String(localized: "Shell commands approved for this version: \(summary.shellCount)", comment: "A routine file's shell steps were approved; the argument is how many"), tone: .success)
                }
                ForEach(Array(commands.enumerated()), id: \.offset) { _, command in ExpandableText(collapsed: command, full: command, mono: true) }
            }
        } header: { header("What it does") }
            .listRowBackground(Color.rickSurface)
    }

    private static func symbol(_ kind: String) -> String {
        switch kind {
        case "run": "terminal"
        case "llm": "sparkles"
        case "approval": "hand.raised"
        default: "wrench.and.screwdriver"
        }
    }

    private var limits: some View {
        let lines = summary?.limits ?? managedLimits
        return Section {
            if lines.isEmpty { Text("No limits set.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
            ForEach(lines, id: \.self) { Text(verbatim: $0).font(.rickCaption).fixedSize(horizontal: false, vertical: true) }
        } header: { header("Limits") }
            .listRowBackground(Color.rickSurface)
    }

    private var managedLimits: [String] {
        let options = routine.options
        var lines = [options.location == .anyDevice ? String(localized: "Runs on your Mac or iPhone") : String(localized: "Runs on your Mac")]
        if let minutes = options.minutes { lines.append(String(localized: "Up to \(minutes) min a run", comment: "A routine's time limit")) }
        if let tokens = options.tokens { lines.append(String(localized: "Up to \(tokens.formatted()) tokens a run")) }
        if let model = options.model { lines.append(String(localized: "Model: \(model)")) }
        if options.retries > 0 { lines.append(String(localized: "Retries after a failure: \(options.retries)")) }
        return lines
    }

    @ViewBuilder private var allowed: some View {
        if let allow = summary?.allow, !allow.isEmpty {
            Section {
                ForEach(allow, id: \.self) { item in Label { Text(verbatim: item).lineLimit(2).truncationMode(.middle) } icon: { Image(systemName: "checkmark.shield") }.font(.rickCaption) }
            } header: { header("Allowed while you’re away") }
                .listRowBackground(Color.rickSurface)
        }
    }

    private func fileSection(_ file: RoutineFileRef) -> some View {
        Section {
            Text(verbatim: file.summary.displayPath).font(.rickCaption).lineLimit(1).truncationMode(.middle)
            Text(verbatim: String(localized: "Version \(String(file.hash.prefix(8)))", comment: "The first characters of a routine file's hash")).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            Text("The file is on your Mac.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
        } header: { header("File") }
            .listRowBackground(Color.rickSurface)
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
            if hasMore { Button(open ? "Show less" : "Show more") { open.toggle() }.font(.rickFootnote).buttonStyle(.borderless).frame(minHeight: RickSize.hitTarget, alignment: .leading) }
        }
    }
}
