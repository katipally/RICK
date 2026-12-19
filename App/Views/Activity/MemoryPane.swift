import AppKit
import RChat
import RHome
import RMCP
import SwiftUI
import UniformTypeIdentifiers

/// Activity > Memory: everything Rick knows about the person in one place. How learning is going, what is always in mind (About you and the facts they said or confirmed),
/// everything else it recalls when relevant, recent changes with Undo, lessons, learned skills and routes, the folder, and the learning switches.
struct MemoryPane: View {
    @Bindable var core: RickCore
    @State private var lazyModel: LazyModel<MemoryModel>
    @State private var query = ""
    /// The About you drafts while it is being edited.
    @State private var aboutYou: (profile: String, instructions: String)?
    @State private var confirmingForgetAll = false
    @State private var routeToForget: LearnedRoute?
    @Environment(\.settingsReport) private var report
    @Environment(\.notchHost) private var host
    private var model: MemoryModel { lazyModel.value }

    init(core: RickCore) {
        self.core = core
        _lazyModel = State(initialValue: LazyModel { MemoryModel(core: core) })
    }

    var body: some View {
        SettingsPage {
            if !model.facts.isEmpty { ListSearchField(title: "Filter memories", prompt: "Filter memories", text: $query).onExitCommand { query = "" } }
            learning
            if !model.hasStore {
                StatusLabel(text: "Memory is not available in this build.", tone: .warning)
            } else if !model.loaded {
                ProgressView().controlSize(.small)
            } else {
                alwaysInMind
                everythingElse
                recentChanges
            }
            lessons
            skills
            routes
            remembers
            SettingsSection("Learning") {
                SettingsToggle("Suggest things to remember",
                               footnote: "After a reply, Rick may offer to remember a lasting fact you stated about yourself, such as a pet's name. It reads only your own typed or spoken words and Rick's reply before them, never a page, mail, file or tool result, using the model you selected, which may be a cloud model. With Learn automatically off, nothing is saved until you say Yes.",
                               isOn: Binding(get: { core.memorySuggestions }, set: { value in report.attempt { try core.setMemorySuggestions(value) } }))
                SettingsToggle("Learn automatically",
                               footnote: "Rick saves everyday facts you state about yourself without asking, and with a model selected, keeps rules from your corrections as hints, not orders. Health, money, legal, home location and other people's private details still ask first. Anything you wrote or edited yourself is never changed without asking. See and undo it all above.",
                               isOn: Binding(get: { core.learnAutomatically }, set: { value in report.attempt { try core.setLearnAutomatically(value) } }))
            }
        }
        .task(id: core.memoryChanges) { await model.load() }
        .task { await model.followLearner() }
        .onDisappear { model.rescan = true }
        .onChange(of: model.error) { if let message = model.error { report.fail(message); model.error = nil } }
        .holdsNotchOpen(aboutYou != nil)
        .heldConfirmationDialog("Forget everything Rick remembers?", isPresented: $confirmingForgetAll) {
            Button("Forget all", role: .destructive) {
                aboutYou = nil
                core.memoryPass?.clear()
                Task { await model.forgetAll() }
            }
        } message: { Text("This forgets every fact on all your devices, your About you lines, lessons, what was let go and the undo history. It cannot be undone.") }
        .heldConfirmationDialog("Forget this route?", item: $routeToForget) { route in
            Button("Forget route", role: .destructive) { model.forgetRoute(route) }
        } message: { route in Text("Rick will no longer offer the steps for “\(route.goal)”. This cannot be undone.") }
    }

    // MARK: Learning

    @ViewBuilder private var learning: some View {
        if let state = model.learner {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                switch state {
                case .paused(let reason):
                    StatusLabel(text: "Learning paused: \(reason)", tone: .warning)
                    Spacer(minLength: 0)
                    Button("Retry") { Task { await model.retryLearning() } }.buttonStyle(.rick(.ghost, size: .compact))
                        .help("Reads the waiting messages again now; nothing was skipped")
                case .running:
                    StatusLabel(text: "Learning from your recent chats", tone: .accent, symbol: "ellipsis.circle")
                case .idle(let last, let name):
                    if core.memorySuggestions || core.learnAutomatically {
                        StatusLabel(text: "\(Self.learningLine(last: last, model: name))", tone: .success, symbol: "circle.fill")
                        Spacer(minLength: 0)
                        Button("Pause") { model.setLearning(false) }.buttonStyle(.rick(.ghost, size: .compact))
                            .help("Turns off both learning switches below")
                    } else {
                        StatusLabel(text: "Learning off", symbol: "pause.circle")
                        Spacer(minLength: 0)
                        Button("Turn on") { model.setLearning(true) }.buttonStyle(.rick(.ghost, size: .compact))
                    }
                }
            }
        }
    }

    private static func learningLine(last: Date?, model: String?) -> String {
        guard let last else { return String(localized: "Learning on, has not run yet") }
        let ago = last.formatted(.relative(presentation: .named))
        return model.map { String(localized: "Learning on, last ran \(ago) with \($0)") } ?? String(localized: "Learning on, last ran \(ago)")
    }

    // MARK: Always in mind

    private var alwaysInMind: some View {
        let mind = model.mind, shown = MemoryModel.matching(mind.facts, query)
        let fraction = Double(mind.used) / Double(max(mind.limit, 1))
        return VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "Always in mind")
                Spacer(minLength: 0)
                Text("\(mind.used.formatted()) of \(mind.limit.formatted()) characters").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).monospacedDigit()
            }
            ProgressView(value: min(fraction, 1)).tint(fraction >= 0.8 ? Color.rickWarning : Color.rickAccent)
                .accessibilityLabel("Always in mind").accessibilityValue("\(mind.used.formatted()) of \(mind.limit.formatted()) characters")
            aboutYouCard
            Text("Facts you said or confirmed, \(model.factsUsed.formatted()) of \(MemoryStore.factsCeiling.formatted()) characters").font(.rickFootnote.weight(.semibold)).foregroundStyle(Color.rickTextTertiary)
                .fixedSize(horizontal: false, vertical: true).padding(.top, RickSpacing.xs)
            if shown.isEmpty {
                RickEmptyState(inline: query.isEmpty ? "Nothing yet. What you tell Rick about yourself, and what you pin, stays in mind here, for example “remember that I prefer short answers”." : "No memory matches.")
            } else {
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) { ForEach(shown) { FactRow(model: model, fact: $0) } }
            }
        }
    }

    private var aboutYouCard: some View {
        let mind = model.mind
        let lines = (mind.aboutYou.split(separator: "\n") + mind.howRickWorks.split(separator: "\n")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xs) {
                Text("About you").font(.rickRowEmphasis)
                Text(MemorySource.you.label).font(.rickFootnote.weight(.semibold)).foregroundStyle(Color.rickTextSecondary)
                    .padding(.horizontal, RickSpacing.xs).background(Capsule().fill(Color.rickSurface))
                Text("\(model.aboutYouUsed.formatted()) of \(MemoryModel.aboutYouLimit.formatted()) characters").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                Spacer(minLength: 0)
                if aboutYou == nil {
                    Button("Edit") { aboutYou = (mind.aboutYou, mind.howRickWorks) }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Edit About you")
                }
            }
            if let draft = aboutYou {
                Text("About you, one “Label: value” line each").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                RickTextField("About you", text: Binding(get: { aboutYou?.profile ?? "" }, set: { aboutYou?.profile = $0 }), prompt: "Name: Sam", lines: 2...8, returnInsertsNewline: true, focusOnAppear: true)
                Text("How Rick should work").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                RickTextField("How Rick should work", text: Binding(get: { aboutYou?.instructions ?? "" }, set: { aboutYou?.instructions = $0 }), prompt: "Keep replies short", lines: 2...8,
                              returnInsertsNewline: true, writingTools: true)
                if draft.instructions.count > MemoryModel.instructionsLimit {
                    StatusLabel(text: "Keep how Rick should work under \(MemoryModel.instructionsLimit.formatted()) characters.", tone: .warning)
                }
                HStack(spacing: RickSpacing.sm) {
                    Spacer(minLength: 0)
                    Button("Cancel") { aboutYou = nil }.buttonStyle(.rick(.ghost, size: .compact)).keyboardShortcut(.cancelAction)
                    Button("Save") {
                        aboutYou = nil
                        Task { await model.saveAboutYou(profile: draft.profile, instructions: draft.instructions) }
                    }
                    .buttonStyle(.rick(.secondary, size: .compact))
                    .disabled(draft.instructions.count > MemoryModel.instructionsLimit)
                }
            } else {
                Text(lines.isEmpty ? String(localized: "Nothing yet. Tell Rick your name and how it should answer.") : lines.joined(separator: " · "))
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }

    // MARK: Everything else

    private var everythingElse: some View {
        let inMind = Set(model.mind.facts.map(\.id)), movedOut = Set(model.mind.movedOut.map(\.id))
        let rest = model.facts.filter { !inMind.contains($0.id) }, shown = MemoryModel.matching(rest, query)
        return VStack(alignment: .leading, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                RickSectionHeader(title: "Everything else (\(rest.count.formatted()))")
                Text("Recalled when a message is about it.").settingsFootnote(.rickTextSecondary)
            }
            if shown.isEmpty {
                RickEmptyState(inline: query.isEmpty ? "Nothing else yet. Facts Rick learns or you tell it, past what stays in mind, wait here." : "No memory matches.")
            } else {
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) { ForEach(shown) { FactRow(model: model, fact: $0, movedOut: movedOut.contains($0.id)) } }
            }
            if model.facts.count >= MemoryStore.scanLimit {
                Text("Showing the newest \(MemoryStore.scanLimit.formatted()). Older memories stay in the folder.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
        }
    }

    // MARK: Recent changes

    private var recentChanges: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "Recent changes")
            if model.changes.isEmpty {
                RickEmptyState(inline: "Nothing changed yet. When Rick saves, changes or lets go of a memory, it shows here and you can undo it.")
            } else {
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) { ForEach(model.changes) { ChangeRow(model: model, change: $0) } }
            }
        }
    }

    // MARK: Lessons, skills, routes

    private var lessons: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "Lessons (\(model.lessons.count))", size: .compact)
            if model.lessons.isEmpty {
                RickEmptyState(inline: !core.learnAutomatically ? "Learn automatically is off, so Rick keeps no rules from your corrections. Turn it on under Learning below."
                               : core.selectedModel == nil ? "Lessons need a model. Pick one in Settings, Brain, and Rick will keep rules from times you correct it."
                               : "Nothing yet. When you correct Rick, such as “next time ask first”, the rule it keeps shows here.")
            } else {
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                    ForEach(model.lessons.prefix(MemoryModel.rowLimit)) { LessonRow(model: model, lesson: $0, usage: model.usage[$0.id]) }
                }
                if model.lessons.count > MemoryModel.rowLimit { Text("\((model.lessons.count - MemoryModel.rowLimit).formatted()) older lessons stay in the folder.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            }
        }
    }

    private var skills: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "Learned skills (\(model.skills.count))", size: .compact)
            if model.skills.isEmpty {
                RickEmptyState(inline: "Nothing yet. After Rick finishes a new kind of task you asked for, it may save the steps as a skill, and it shows here.")
            } else {
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                    ForEach(model.skills.prefix(MemoryModel.rowLimit)) { SkillRow(model: model, skill: $0) }
                }
                if model.skills.count > MemoryModel.rowLimit { Text("\((model.skills.count - MemoryModel.rowLimit).formatted()) more in Connections, Skills.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            }
        }
    }

    private var routes: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "Learned routes (\(model.routes.count))", size: .compact)
            if model.routes.isEmpty {
                RickEmptyState(inline: "Nothing yet. After Rick finishes and checks a task in your apps, it saves the route and offers it when a similar goal comes back.")
            } else {
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                    ForEach(model.routes.prefix(MemoryModel.rowLimit)) { route in RouteRow(route: route) { routeToForget = route } }
                }
            }
        }
    }

    // MARK: The folder

    private var remembers: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSectionHeader(title: "What Rick remembers", actionTitle: "Open folder") { NSWorkspace.shared.open(core.home.memory) }
            Text("Each memory is a plain text file in ~/.rick/memory that you can read, edit or delete by hand. Rick saves one when you ask it to, or on its own for low-stakes facts while Learn automatically is on. Forgetting can be undone. Edit a memory here and Rick will not change it on its own.")
                .settingsFootnote(.rickTextSecondary)
            if !model.isEmpty {
                HStack(spacing: RickSpacing.md) {
                    Button("Export all as Markdown…") { export() }
                        .help("Saves About you, your memories, lessons and what was let go as one Markdown file")
                    Button("Forget all memories…", role: .destructive) { confirmingForgetAll = true }
                        .help("Forgets About you, every memory and lesson, and what was let go, on all your devices")
                }.font(.rickCaption)
            }
            if !model.letGo.isEmpty {
                DisclosureGroup("Let go (\(model.letGo.count.formatted()))") {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.sm) { ForEach(model.letGo.prefix(MemoryModel.rowLimit)) { letGoRow($0) } }.padding(.top, RickSpacing.sm)
                }.font(.rickCaption)
            }
        }
    }

    private func letGoRow(_ fact: MemoryFact) -> some View {
        HStack(alignment: .top, spacing: RickSpacing.md) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(fact.text).font(.rickRow).foregroundStyle(Color.rickTextSecondary).strikethrough().fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let gone = fact.archive {
                    Text("let go, \(gone.reason.label), \(gone.date.formatted(date: .abbreviated, time: .omitted))").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
            }
            Spacer(minLength: 0)
            Button("Bring back") { Task { await model.restore(fact) } }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Bring back \(fact.text)")
        }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Rick memories.md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.present(holding: host) { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do { try await model.exportText().write(to: url, atomically: true, encoding: .utf8); model.error = nil }
                catch { model.error = String(localized: "Could not save the export: \(error.localizedDescription)") }
            }
        }
    }
}

/// One saved fact: its words, the quote it rests on, its status and where it came from, and Pin, Edit and Forget. Forget asks why, and the answer may stay empty.
private struct FactRow: View {
    let model: MemoryModel
    let fact: MemoryFact
    var movedOut = false
    /// The text being edited; nil while the row only shows the fact.
    @State private var draft: String?
    /// Why it is being forgotten; nil until Forget is pressed.
    @State private var reason: String?

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                if draft != nil {
                    RickTextField("Edit this memory", text: Binding(get: { draft ?? "" }, set: { draft = $0 }), prompt: "Memory", lines: 1...6, writingTools: true, focusOnAppear: true) { save() }
                } else {
                    Text(fact.text).font(.rickRow).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !fact.source.isEmpty, fact.source != fact.text {
                    Text("“\(fact.source)”").italic().font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                Text("\(Text(fact.status.label).foregroundStyle(statusColor).bold()) · \(details)").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            }
            if reason != nil {
                RickTextField("Why forget it", text: Binding(get: { reason ?? "" }, set: { reason = $0 }), prompt: "Why, if you like (optional)", focusOnAppear: true) { forget() }
            }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                if draft != nil {
                    Button("Cancel") { draft = nil }.buttonStyle(.rick(.ghost, size: .compact)).keyboardShortcut(.cancelAction)
                    Button("Save") { save() }.buttonStyle(.rick(.secondary, size: .compact))
                        .disabled(draft?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
                        .accessibilityHint("Rick will not change this memory on its own after you edit it")
                } else if reason != nil {
                    Button("Cancel") { reason = nil }.buttonStyle(.rick(.ghost, size: .compact)).keyboardShortcut(.cancelAction)
                    Button("Forget", role: .destructive) { forget() }.buttonStyle(.rick(.secondary, size: .compact))
                        .help("Forgets it on all your devices. Undo it under Recent changes.")
                } else {
                    Button(fact.pinned ? LocalizedStringKey("Unpin") : LocalizedStringKey("Pin")) { Task { await model.pin(fact, !fact.pinned) } }.buttonStyle(.rick(.ghost, size: .compact))
                        .help(fact.pinned ? Text("Lets it rank like the rest again") : Text("Keeps it always in mind, ahead of everything else"))
                        .accessibilityLabel(fact.pinned ? Text("Unpin \(fact.text)") : Text("Pin \(fact.text)"))
                    Button("Edit") { draft = fact.text }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Edit \(fact.text)")
                    Button("Forget") { reason = "" }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Forget \(fact.text)")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
        .holdsNotchOpen(draft != nil || reason != nil)
    }

    private var statusColor: Color {
        switch fact.status {
        case .confirmed: .rickSuccess
        case .tentative: .rickWarning
        case .learned: .rickTextPrimary
        }
    }

    /// Where it came from and when, such as "Learned · on iPhone · Pinned · Dec 2, 2026".
    private var details: String {
        [fact.provenance.label, fact.writer?.surface == "phone" ? String(localized: "on iPhone") : nil, fact.pinned ? String(localized: "Pinned") : nil,
         movedOut ? String(localized: "moved out of mind") : nil, fact.created.formatted(date: .abbreviated, time: .omitted)].compactMap { $0 }.joined(separator: " · ")
    }

    private func save() {
        guard let text = draft, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = nil
        Task { await model.revise(fact, to: text) }
    }

    private func forget() {
        let why = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        reason = nil
        Task { await model.forget(fact, reason: why) }
    }
}

private struct ChangeRow: View {
    let model: MemoryModel
    let change: MemoryModel.Change

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            Text(change.title).font(.rickCaption).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
            Text(change.date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize()
            switch change.undo {
            case .pass:
                Button("Undo this pass") { Task { await model.undo(change) } }.buttonStyle(.rick(.ghost, size: .compact)).fixedSize()
                    .help("Reverses every change this pass made, unless you changed it since")
            case .fact:
                Button("Undo") { Task { await model.undo(change) } }.buttonStyle(.rick(.ghost, size: .compact)).fixedSize()
                    .accessibilityLabel("Undo: \(change.title)")
            case nil:
                if change.undone { Label("Undone", systemImage: "arrow.uturn.backward").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize() }
            }
        }
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
        .accessibilityElement(children: .contain)
    }
}

private struct SkillRow: View {
    let model: MemoryModel
    let skill: LearnedSkill

    var body: some View {
        // Saving touches the marker too, so a read within the first minute is the save itself.
        let used = skill.lastRead > skill.saved.addingTimeInterval(60) ? String(localized: "last used \(skill.lastRead.formatted(date: .abbreviated, time: .omitted))") : String(localized: "not used yet")
        let details = [String(localized: "Saved \(skill.saved.formatted(date: .abbreviated, time: .omitted))"), used, skill.patched ? String(localized: "changed by Rick since") : nil].compactMap { $0 }
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(skill.name).font(.rickRow).lineLimit(2).textSelection(.enabled)
                if !skill.description.isEmpty { Text(skill.description).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(4).fixedSize(horizontal: false, vertical: true) }
                if !skill.request.isEmpty { Text("From: “\(skill.request)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(3).fixedSize(horizontal: false, vertical: true) }
                Text(details.joined(separator: ", ")).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                if skill.patched {
                    Button("Undo change") { Task { await model.revertSkill(skill) } }.buttonStyle(.rick(.ghost, size: .compact))
                        .help("Puts back the skill as it was before Rick last changed it").accessibilityLabel("Undo the last change to skill \(skill.name)")
                }
                Button("Forget") { Task { await model.forgetSkill(skill) } }.buttonStyle(.rick(.ghost, size: .compact))
                    .help("Stops using it; you can restore it in Connections, Skills").accessibilityLabel("Forget skill \(skill.name)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}

private struct RouteRow: View {
    let route: LearnedRoute
    let forget: () -> Void

    var body: some View {
        let used = route.uses == 0 ? String(localized: "not used yet") : route.uses == 1 ? String(localized: "used once") : String(localized: "used \(route.uses) times")
        let details = [route.apps.joined(separator: ", "), String(localized: "saved \(route.saved.formatted(date: .abbreviated, time: .omitted))"), used,
                       route.demoted ? String(localized: "stopped working, no longer offered") : nil].compactMap { $0 }.filter { !$0.isEmpty }
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(route.goal).font(.rickRow).lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text(details.joined(separator: ", ")).font(.rickFootnote).foregroundStyle(route.demoted ? Color.rickWarning : Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                Button("Forget…", action: forget).buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Forget route \(route.goal)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}

private struct LessonRow: View {
    let model: MemoryModel
    let lesson: MemoryFact
    let usage: MemoryUsage?
    /// The text being edited; nil while the row only shows the lesson.
    @State private var draft: String?

    var body: some View {
        let created = lesson.created.formatted(date: .abbreviated, time: .omitted)
        let injected = usage?.injected ?? 0, misses = usage?.misses ?? 0
        let used = injected == 0 ? String(localized: "Not used yet") : injected == 1 ? String(localized: "Used once") : String(localized: "Used \(injected) times")
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                if draft != nil {
                    RickTextField("Edit this lesson", text: Binding(get: { draft ?? "" }, set: { draft = $0 }), prompt: "Lesson", lines: 1...6, writingTools: true)
                } else {
                    Text(lesson.text).font(.rickRow).lineLimit(6).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !lesson.source.isEmpty { Text("You said: “\(lesson.source)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(2) }
                if let did = lesson.did, !did.isEmpty { Text("After Rick: “\(did)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true) }
                Text(lesson.writer?.path == .retrospective ? String(localized: "Learned after a task, \(created)") : String(localized: "From a correction, \(created)"))
                    .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
                Text(misses == 0 ? used : String(localized: "\(used), you corrected Rick after \(misses)")).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                if draft == nil {
                    Button("Edit") { draft = lesson.text }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Edit this lesson")
                    Button("Forget") { Task { await model.forgetLesson(lesson) } }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Forget this lesson")
                } else {
                    Button("Cancel") { draft = nil }.buttonStyle(.rick(.ghost, size: .compact))
                    Button("Save") {
                        let text = draft ?? ""
                        draft = nil
                        Task { await model.revise(lesson, to: text, lesson: true) }
                    }
                    .buttonStyle(.rick(.secondary, size: .compact))
                    .disabled(draft?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}
