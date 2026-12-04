import RCore
import RDesign
import RStore
import SwiftUI

/// One routine: when it runs, whether it is on, how it went lately, and what to do with it. A routine that is a file or is managed by Rick is described, not edited:
/// the person asks Rick to change or remove it, or asks the Mac to run it now. A reminder opens its editor.
struct RoutineSheet: View {
    let routineID: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var routine: Routine?
    @State private var runs: [RoutineRun] = []
    @State private var loaded = false
    @State private var asked = false
    @State private var confirmingDelete = false
    @State private var editing = false
    @State private var commands: [String] = []
    @State private var commandsFor: String?

    var body: some View {
        NavigationStack {
            Group {
                if let routine { details(routine) } else if loaded { RickEmptyState(symbol: "questionmark.circle", title: "This routine is gone", message: "It was deleted on another device.") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.rickSolid)
            .navigationTitle(routine?.name ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Close", role: .close) { dismiss() } }
                if let routine, routine.action == .remind { ToolbarItem(placement: .topBarLeading) { Button("Edit") { editing = true } } }
            }
            .sheet(isPresented: $editing) { ReminderEditor(routine: routine).presentationBackground(Color.rickSolid) }
        }
        .task(id: app.routines.groups) { await reload() }
    }

    private func reload() async {
        async let latest = app.routines.routine(routineID)
        async let history = app.routines.runs(of: routineID)
        (routine, runs) = await (latest, history)
        loaded = true
        if let found = routine, found.file?.hash != commandsFor {
            commandsFor = found.file?.hash
            commands = await app.routines.shellCommands(of: found)
        }
        if runs.contains(where: \.isUnread) { await app.routines.markRead(routineID) }
    }

    private func details(_ routine: Routine) -> some View {
        List {
            if let failure = app.routines.failure {
                Label { Text(verbatim: failure) } icon: { Image(systemName: RickTone.error.symbol) }
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickError)
                    .listRowBackground(Color.rickError.opacity(RickOpacity.wash))
            }
            let enabled = Binding(get: { routine.enabled }, set: { on in Task { await app.routines.setEnabled(routine.id, on); await reload() } })
            if described(routine) {
                RoutineDefinitionSections(routine: routine, commands: commands, enabled: enabled)
            } else {
                Section {
                    LabeledContent("Schedule") { Text(verbatim: routine.schedule.summary(in: routine.timeZone(system: .autoupdatingCurrent))) }
                    Toggle("On", isOn: enabled).tint(Color.rickAccent)
                    LabeledContent("Runs on") { (routine.options.location == .anyDevice ? Text("Mac or iPhone") : Text("Your Mac")) }
                    LabeledContent("Next run") { next(routine) }
                }
                .listRowBackground(Color.rickSurface)
            }
            if let missed = missedRun {
                Section {
                    Label { Text(verbatim: missed) } icon: { Image(systemName: RickTone.warning.symbol) }
                        .font(.rickCaption)
                        .foregroundStyle(Color.rickWarning)
                }
                .listRowBackground(Color.rickWarning.opacity(RickOpacity.wash))
            }
            Section { recent } header: { RickSectionHeader(title: "Recent runs").textCase(nil) }
                .listRowBackground(Color.rickSurface)
            Section { actions(routine) }
                .listRowBackground(Color.clear)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    /// A routine that does something each time is a file or managed by Rick, so it is read here and changed by asking.
    private func described(_ routine: Routine) -> Bool { routine.action == .prompt && !routine.isFollowUp }

    @ViewBuilder
    private func next(_ routine: Routine) -> some View {
        if !routine.enabled { Text("Off") } else if let date = routine.nextAt { NextRunText(date: date) } else { Text("None coming") }
    }

    /// The newest run was skipped, for the reason it recorded, such as the Mac being asleep.
    private var missedRun: String? {
        guard let last = runs.first, last.kind == .skipped else { return nil }
        return last.note.isEmpty ? String(localized: "Missed its last run.") : String(localized: "Missed its last run. \(last.note)")
    }

    @ViewBuilder
    private var recent: some View {
        if runs.isEmpty {
            RickEmptyState(inline: "It has not run yet.")
        } else {
            ForEach(runs) { run in
                let when = Text(run.slotAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    ViewThatFits(in: .horizontal) {
                        HStack { when; Spacer(minLength: RickSpacing.sm); outcome(run) }
                        VStack(alignment: .leading, spacing: RickSpacing.xxs) { when; outcome(run) }
                    }
                    .font(.rickCaption)
                    if let blocked = run.taskBlocked { Text(verbatim: blocked).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
                    if let summary = run.summary { Text(verbatim: summary).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(6) }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func outcome(_ run: RoutineRun) -> some View {
        let look: (LocalizedStringKey, String, RickTone) = switch (run.kind, run.taskStatus) {
        case (.skipped, _): ("Missed", "moon.zzz", .warning)
        case (.quiet, _): ("Nothing new", "minus.circle", .neutral)
        case (_, .completed?): ("Done", "checkmark.circle.fill", .success)
        case (_, .failed?): ("Failed", "exclamationmark.triangle.fill", .error)
        case (_, .cancelled?): ("Stopped", "stop.circle", .neutral)
        case (_, .needsApproval?), (_, .needsInput?): ("Needs you", "hand.raised.fill", .warning)
        default: ("Started", "circle.dotted", .accent)
        }
        return Label(look.0, systemImage: look.1).foregroundStyle(look.2.color)
    }

    private func actions(_ routine: Routine) -> some View {
        VStack(spacing: RickSpacing.sm) {
            if routine.action == .prompt, routine.file?.summary.isBroken != true {
                Button {
                    asked = true
                    Task { await app.routines.runNow(routine.id) }
                } label: {
                    Text("Run now").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                }
                .buttonStyle(.rick(.primary))
                if asked { Text("Asked your Mac. It runs once as soon as the Mac is awake and has the request.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).multilineTextAlignment(.center) }
            }
            if routine.file != nil {
                Button { app.startChat(asking: RoutineAsk.change(routine)) } label: {
                    Text("Ask Rick to change").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                }
                .buttonStyle(.rick(.secondary))
                Button(role: .destructive) { app.startChat(asking: RoutineAsk.remove(routine)) } label: {
                    Text("Ask Rick to remove").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                }
                .buttonStyle(.rick(.destructive))
            } else if !routine.isManaged {
                Button(role: .destructive) { confirmingDelete = true } label: {
                    Text("Delete").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                }
                .buttonStyle(.rick(.destructive))
            }
        }
        .confirmationDialog("Delete this routine?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete routine", role: .destructive) {
                Task {
                    await app.routines.delete(routine.id)
                    if app.routines.failure == nil { dismiss() }
                }
            }
            Button("Keep it", role: .cancel) {}
        } message: {
            Text("It is removed on every device and cannot be undone.")
        }
    }
}
