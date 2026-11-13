import RChat
import RStore
import SwiftUI

/// Chats-list state that outlives the view, so a tab switch keeps the search and the filter.
/// `selected` is the past chat open read-only, which is also what the tray reads to offer "Continue".
@MainActor @Observable
final class HistoryUIState {
    var query = ""
    var browser: HistoryBrowser?
    var selected: SessionManager.SegmentSummary?
    var detail: HistoryFeed?
    var detailPosition = ScrollPosition(edge: .bottom)
    var filter = ChatsFilter.all
    /// The task a notification opened, shown expanded in Tasks.
    var focusedTask: String?
    /// A chat other than the live one is open in the Chats tab, so the tray offers to continue it.
    var viewingPastChat: Bool { selected != nil }
    /// Opens Routines > Memory. Set by the notch, which owns the tabs.
    @ObservationIgnored var showMemory: () -> Void = {}

    func closeDetail() { selected = nil; detail = nil }
}

/// The Chats list: the live chat, the tasks that need the person or run, and every past conversation (session segment) as one chat.
/// The list pages in as it scrolls and searches message text; opening a conversation
/// pages through its exchange with the same rows as the live transcript.
struct HistoryView: View {
    let chat: ChatStore
    let inbox: DelegateInbox
    @Bindable var ui: HistoryUIState
    var onDelete: (String) -> Void = { _ in }
    /// "Continue this conversation": reopens the segment as the live chat.
    var onContinue: (String) -> Void = { _ in }
    var onNewChat: () -> Void = {}
    /// Goes back to the live chat.
    var onShowLive: () -> Void = {}
    @Environment(\.rickContentHidden) private var hidden
    @State private var detailKeeper = PrependKeeper()
    /// The message a search result opened, scrolled into view once the page arrives.
    @State private var focusedMessageID: String?
    /// Typed or confirmed in the list itself: a system dialog would pop at the screen's bottom and the notch would close.
    private enum Inline: Equatable {
        case newSideChat
        case rename(String)
        case delete(String)
    }
    @State private var inline: Inline?
    @State private var nameText = ""
    @State private var factsText = ""
    @ScaledMetric(relativeTo: .body) private var searchMin = 140
    @Environment(\.settingsReport) private var report

    private var sessions: SessionManager { chat.sessions }

    var body: some View {
        ZStack {
            if let selected = ui.selected {
                conversationDetail(selected)
                    .transition(.opacity)
            } else {
                conversationList
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if let error = ui.browser?.failure ?? ui.detail?.failure {
                Text(error).font(.rickCaption).foregroundStyle(Color.rickError).padding(RickSpacing.sm)
            }
        }
        .rickAnimation(RickMotion.content, value: ui.selected?.id)
        .rickAnimation(RickMotion.content, value: inline)
        .task(id: ui.query) {
            if !ui.query.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            let browser = ui.browser ?? HistoryBrowser(sessions: sessions)
            ui.browser = browser
            await browser.show(query: ui.query)
        }
    }

    private func title(for segment: SessionManager.SegmentSummary) -> String {
        segment.title ?? (segment.preview.isEmpty ? String(localized: "Conversation") : segment.preview)
    }

    // MARK: - List

    private var searchField: some View {
        HStack(spacing: RickSpacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextTertiary)
            TextField("Search conversations", text: $ui.query)
                .textFieldStyle(.plain)
                .font(.rickBody)
                .foregroundStyle(Color.rickTextPrimary)
            if !ui.query.isEmpty {
                Button { ui.query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.rickCaption)
                        .foregroundStyle(Color.rickTextTertiary)
                        .contentShape(Circle())
                }
                .buttonStyle(.rick(.ghost, size: .bare))
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, RickSpacing.md)
        .padding(.vertical, RickSpacing.sm)
        .background(Color.rickSurface, in: .rect(cornerRadius: RickRadius.card))
    }

    private var searching: Bool { ui.browser?.isSearching == true }
    private var idle: Bool { chat.phase == .idle }

    /// The live chat's name: its stored title, else how its first message begins.
    private var currentTitle: String {
        if let title = ui.browser?.entries.first(where: { $0.id == chat.activeSegmentID })?.summary.title { return title }
        let first = chat.messages.first { $0.role == .user }?.text.split(whereSeparator: \.isNewline).first
        return first.map(String.init) ?? String(localized: "Conversation")
    }

    private func taskRows(_ kind: DelegateInbox.Section) -> [TaskRecord] { ui.filter == .all && !searching ? inbox.rows(kind) : [] }

    private var headerButtons: some View {
        HStack(spacing: RickSpacing.sm) {
            NewSideChatButton(busy: !idle) { nameText = ""; factsText = ""; inline = .newSideChat }.disabled(!idle)
            NewChatButton(busy: !idle, action: onNewChat).disabled(!idle)
        }
    }

    /// The search takes the row when it fits and a row of its own when the panel is narrow.
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.sm) {
                if ui.filter == .tasks { Spacer(minLength: 0) } else { searchField.frame(minWidth: searchMin) }
                headerButtons
            }
            VStack(alignment: .trailing, spacing: RickSpacing.sm) {
                if ui.filter != .tasks { searchField }
                headerButtons
            }
        }
    }

    private func createSideChat() {
        let title = nameText, facts = PinnedFacts.lines(factsText)
        inline = nil
        Task {
            do {
                let id = try await sessions.createSideChat(title: title, facts: facts)
                await ui.browser?.show(query: ui.query)
                onContinue(id)
            } catch { report.fail(ChatStore.storageFailure(error)) }
        }
    }

    private func rename(_ segment: SessionManager.SegmentSummary) {
        let title = nameText
        inline = nil
        Task {
            do {
                try await sessions.rename(segmentID: segment.id, title: title)
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                ui.browser?.rename(segment.id, to: trimmed.isEmpty ? nil : trimmed)
            } catch { report.fail(ChatStore.storageFailure(error)) }
        }
    }

    private func delete(_ segment: SessionManager.SegmentSummary) {
        inline = nil
        Task {
            do {
                try await sessions.deleteSegment(segment.id)
                onDelete(segment.id)
                ui.browser?.remove(segment.id)
            } catch { report.fail(ChatStore.storageFailure(error)) }
        }
    }

    private func beginRename(_ segment: SessionManager.SegmentSummary) {
        nameText = segment.title ?? ""
        inline = .rename(segment.id)
    }

    /// The live chat's summary, when the browser has loaded it.
    private var currentSummary: SessionManager.SegmentSummary? {
        guard let browser = ui.browser else { return nil }
        return (browser.entries + browser.sideEntries).first { $0.id == chat.activeSegmentID }?.summary
    }

    @ViewBuilder
    private var currentRow: some View {
        if let summary = currentSummary {
            if inline == .rename(summary.id) {
                InlineNameRow(placeholder: "Title", confirmTitle: "Rename", name: $nameText, confirm: { rename(summary) }, cancel: { inline = nil })
            } else {
                CurrentChatRow(
                    title: currentTitle, messageCount: chat.messages.count, open: onShowLive,
                    rename: { beginRename(summary) },
                    toggleArchive: summary.side ? { toggleArchive(summary) } : nil,
                    archived: summary.archived,
                    savePinned: summary.side ? { savePinned($0, for: summary) } : nil,
                    pinnedFacts: summary.pinnedFacts
                )
            }
        } else {
            CurrentChatRow(title: currentTitle, messageCount: chat.messages.count, open: onShowLive)
        }
    }

    @ViewBuilder
    private var conversationList: some View {
        VStack(spacing: RickSpacing.md) {
            header
            if inline == .newSideChat {
                InlineNameRow(placeholder: "Topic", confirmTitle: "Create", name: $nameText, facts: $factsText, confirm: createSideChat, cancel: { inline = nil })
            }
            RickTabs(ChatsFilter.items, selection: $ui.filter, style: .segment)
            if ui.filter == .tasks {
                SettingsPage {
                    AgentTasksView(inbox: inbox, canResume: chat.canResumeTask, focus: $ui.focusedTask) { record in
                        chat.resumeTask(record)
                        onShowLive()
                    }
                }
            } else {
                chatSections
            }
        }
        .task(id: hidden) {
            guard !hidden else { return }
            await ChangeFeed.follow([.rickTasksChanged]) { await inbox.refresh() }
        }
    }

    @ViewBuilder
    private var chatSections: some View {
        let browser = ui.browser
        let currentID = searching ? nil : chat.activeSegmentID
        let tasks = taskRows(.needsYou) + taskRows(.running)
        let runningIn = browser?.sideEntries.isEmpty == false ? inbox.rows(.running).reduce(into: [String: Int]()) { counts, record in record.conversation.map { counts[$0, default: 0] += 1 } } : [:]
        if let browser, browser.isLoaded, browser.entries.isEmpty, currentID == nil, tasks.isEmpty {
            RickEmptyState(symbol: browser.isSearching ? "magnifyingglass" : "clock.arrow.circlepath",
                           title: browser.isSearching ? "No matches" : "No conversations yet")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                    if currentID != nil {
                        Section {
                            currentRow
                        } header: { sectionHeader("Now") }
                    }
                    taskSection(.needsYou, title: "Needs you")
                    taskSection(.running, title: "Running")
                    if let browser, browser.isLoaded {
                        sideChatSection(browser.sideEntries.filter { !$0.summary.archived }, title: "Side chats", excluding: currentID, runningIn: runningIn)
                        if searching {
                            ForEach(browser.entries) { card($0) }
                        } else {
                            ForEach(browser.grouped(excluding: currentID)) { group in
                                Section {
                                    ForEach(group.entries) { card($0) }
                                } header: { sectionHeader(group.bucket.title) }
                            }
                            sideChatSection(browser.sideEntries.filter { $0.summary.archived }, title: "Archived", excluding: currentID, runningIn: runningIn)
                        }
                        if browser.hasMore {
                            Color.clear.frame(height: 1).onAppear { browser.loadMore() }
                        }
                    } else {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, RickSpacing.lg)
                    }
                }
                .padding(.vertical, RickSpacing.md)
            }
            .scrollIndicators(.hidden)
            .rickScrollEdges()
        }
    }

    private func sectionHeader(_ title: LocalizedStringKey) -> some View {
        RickSectionHeader(title: title).padding(.top, RickSpacing.xs)
    }

    @ViewBuilder
    private func taskSection(_ kind: DelegateInbox.Section, title: LocalizedStringKey) -> some View {
        let rows = taskRows(kind)
        if !rows.isEmpty {
            Section {
                ForEach(rows) { record in
                    TaskRow(inbox: inbox, record: record) {
                        ui.filter = .tasks
                        inbox.opened = record.id
                    }
                }
            } header: { sectionHeader(title) }
        }
    }

    @ViewBuilder
    private func sideChatSection(_ entries: [HistoryBrowser.Entry], title: LocalizedStringKey, excluding currentID: String?, runningIn: [String: Int]) -> some View {
        let shown = entries.filter { $0.id != currentID }
        if !searching, !shown.isEmpty {
            Section {
                ForEach(shown) { card($0, running: runningIn[$0.id] ?? 0) }
            } header: { sectionHeader(title) }
        }
    }

    private func toggleArchive(_ segment: SessionManager.SegmentSummary) {
        Task {
            do {
                try await sessions.setArchived(!segment.archived, for: segment.id)
                ui.browser?.setArchived(segment.id, !segment.archived)
            } catch { report.fail(ChatStore.storageFailure(error)) }
        }
    }

    private func savePinned(_ facts: [String], for segment: SessionManager.SegmentSummary) {
        Task {
            do {
                try await sessions.setPinnedFacts(facts, for: segment.id)
                ui.browser?.setPinnedFacts(segment.id, facts)
            } catch { report.fail(ChatStore.storageFailure(error)) }
        }
    }

    @ViewBuilder
    private func card(_ entry: HistoryBrowser.Entry, running: Int = 0) -> some View {
        let current = entry.id == chat.activeSegmentID
        switch inline {
        case .rename(entry.id):
            InlineNameRow(placeholder: "Title", confirmTitle: "Rename", name: $nameText, confirm: { rename(entry.summary) }, cancel: { inline = nil })
        case .delete(entry.id):
            InlineDeleteRow(title: title(for: entry.summary), confirm: { delete(entry.summary) }, cancel: { inline = nil })
        default:
            ConversationCard(
                segment: entry.summary,
                snippet: entry.hit.map { Self.highlighted($0.snippet) },
                isCurrent: current,
                switchable: idle || current,
                open: { if current { onShowLive() } else if idle { open(entry.summary, focus: entry.hit) } },
                rename: { beginRename(entry.summary) },
                delete: { inline = .delete(entry.id) },
                continueAction: current || !idle ? nil : { onContinue(entry.id) },
                running: entry.summary.side ? running : 0,
                toggleArchive: entry.summary.side ? { toggleArchive(entry.summary) } : nil,
                savePinned: entry.summary.side ? { facts in savePinned(facts, for: entry.summary) } : nil
            )
        }
    }

    /// Search snippets mark the matched words with the store's control characters.
    private static func highlighted(_ snippet: String) -> AttributedString {
        var result = AttributedString()
        var run = ""
        var matched = false
        func flush() {
            var part = AttributedString(run)
            if matched {
                part.foregroundColor = .rickTextPrimary
                part.font = .rickCaption.weight(.semibold)
            }
            result += part
            run = ""
        }
        for character in snippet.replacingOccurrences(of: "\n", with: " ") {
            switch String(character) {
            case SessionManager.highlightStart: flush(); matched = true
            case SessionManager.highlightEnd: flush(); matched = false
            default: run.append(character)
            }
        }
        flush()
        return result
    }

    private func open(_ segment: SessionManager.SegmentSummary, focus hit: SessionManager.SearchHit? = nil) {
        let feed = HistoryFeed(sessions: sessions)
        ui.detail = feed
        ui.detailPosition = ScrollPosition(edge: .bottom)
        detailKeeper = PrependKeeper()
        focusedMessageID = hit?.messageID
        ui.selected = segment
        Task { await feed.reset(.segment(segment.id), focus: hit?.messageSeq) }
    }

    // MARK: - Detail (one conversation = one chat)

    private func conversationDetail(_ segment: SessionManager.SegmentSummary) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: RickSpacing.sm) {
                Button {
                    ui.closeDetail()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.rickRowEmphasis)
                        .foregroundStyle(Color.rickTextSecondary)
                        .frame(width: RickSize.iconAction, height: RickSize.iconAction)
                        .background(Circle().fill(Color.rickSurface))
                        .contentShape(Circle())
                }
                .buttonStyle(.rick(.ghost, size: .bare))
                .pointerStyle(.link)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Back to conversations")

                VStack(alignment: .leading, spacing: 1) {
                    Text(segment.title ?? (segment.preview.isEmpty ? String(localized: "Conversation") : segment.preview))
                        .font(.rickBody.weight(.medium))
                        .foregroundStyle(Color.rickTextPrimary)
                        .lineLimit(1)
                    Text(segment.startedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.rickFootnote)
                        .monospacedDigit()
                        .foregroundStyle(Color.rickTextTertiary)
                }
                Spacer(minLength: 0)
                NewChatButton(busy: !idle, action: onNewChat).disabled(!idle)
            }
            .padding(.bottom, RickSpacing.sm)

            if let detail = ui.detail, detail.isReady {
                if detail.items.isEmpty {
                    RickEmptyState(symbol: "bubble.left", title: "This conversation is empty")
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            HistoryRows(items: detail.items, showsDividers: false)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                    if let y = detailKeeper.rowsResized(to: height) { ui.detailPosition.scrollTo(y: y) }
                                }
                            if detail.hasNewer {
                                Color.clear.frame(height: 1).onAppear { detail.requestNewer() }
                            }
                        }
                        .padding(.vertical, RickSpacing.xs)
                    }
                    .scrollPosition($ui.detailPosition)
                    .pagesAbove(detailKeeper, hasMore: detail.hasOlder) {
                        detail.requestOlder(beforeInsert: detailKeeper.willInsertAbove)
                    }
                    .task {
                        if let focusedMessageID { ui.detailPosition.scrollTo(id: focusedMessageID, anchor: .center) }
                    }
                    .scrollIndicators(.hidden)
                    .rickScrollEdges()
                }
            } else {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
        }
    }
}

private struct ConversationCard: View {
    let segment: SessionManager.SegmentSummary
    var snippet: AttributedString? = nil
    var isCurrent = false
    /// False while a reply is being written: opening or continuing another chat waits for it.
    var switchable = true
    let open: () -> Void
    let rename: () -> Void
    let delete: () -> Void
    var continueAction: (() -> Void)? = nil
    /// Background tasks of a side chat that are still working.
    var running = 0
    /// Archives or restores a side chat; nil for any other chat.
    var toggleArchive: (() -> Void)? = nil
    /// Saves a side chat's pinned facts; nil for any other chat.
    var savePinned: (([String]) -> Void)? = nil

    @State private var isHovering = false
    @State private var editingPinned = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: RickSpacing.md) {
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    HStack(spacing: RickSpacing.xs) {
                        if isCurrent {
                            Circle().fill(Color.rickAccent).frame(width: RickSize.dot, height: RickSize.dot)
                                .accessibilityLabel("Current chat")
                        }
                        Text(segment.title ?? (segment.preview.isEmpty ? String(localized: "Conversation") : segment.preview))
                            .font(.rickBody.weight(.medium))
                            .foregroundStyle(Color.rickTextPrimary)
                            .lineLimit(1)
                    }
                    if let snippet {
                        Text(snippet)
                            .font(.rickCaption)
                            .foregroundStyle(Color.rickTextSecondary)
                            .lineLimit(2)
                    }
                    HStack(spacing: RickSpacing.xs) {
                        Text(segment.startedAt.formatted(date: .abbreviated, time: .shortened))
                        Text("·")
                        Text("\(segment.messageCount) messages")
                        if running > 0 {
                            Text("·")
                            Text("\(running) running")
                        }
                        if !segment.pinnedFacts.isEmpty {
                            Text("·")
                            Text("\(segment.pinnedFacts.count) pinned")
                        }
                    }
                    .font(.rickFootnote)
                    .monospacedDigit()
                    .foregroundStyle(Color.rickTextTertiary)
                }
                Spacer()

                // Hover-revealed management, mirrored in the context menu and the accessibility actions.
                if isHovering {
                    HStack(spacing: RickSpacing.hair) {
                        if savePinned != nil { IconAction(symbol: "pin", label: "Pinned facts") { editingPinned = true } }
                        IconAction(symbol: "pencil", label: "Rename conversation", action: rename)
                        if let toggleArchive {
                            IconAction(symbol: segment.archived ? "tray.and.arrow.up" : "archivebox", label: segment.archived ? "Unarchive side chat" : "Archive side chat", action: toggleArchive)
                        }
                        IconAction(symbol: "trash", label: "Delete conversation", action: delete)
                    }
                    .transition(.opacity)
                }

                Image(systemName: "chevron.right")
                    .font(.rickGlyph)
                    .foregroundStyle(Color.rickTextTertiary)
            }
            .padding(RickSpacing.md)
            .contentShape(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .background(
            RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
                .fill(isHovering ? Color.rickSurfaceHover : Color.rickSurface)
                .strokeBorder(Color.rickStroke, lineWidth: 1)
        )
        .contextMenu {
            if let continueAction {
                Button("Continue chat", action: continueAction)
            }
            Button("Rename…", action: rename)
            if savePinned != nil { Button("Pinned facts…") { editingPinned = true } }
            if let toggleArchive { Button(segment.archived ? "Unarchive" : "Archive", action: toggleArchive) }
            Button("Delete", role: .destructive, action: delete)
        }
        .popover(isPresented: $editingPinned) {
            PinnedFactsEditor(facts: segment.pinnedFacts, save: { savePinned?($0); editingPinned = false }, cancel: { editingPinned = false })
        }
        .onHover { hovering in
            withAnimation(RickMotion.micro) { isHovering = hovering }
        }
        .opacity(switchable ? 1 : RickOpacity.dimmed)
        .help(switchable ? "" : String(localized: "Available when Rick finishes its reply"))
        .accessibilityAction(named: Text("Rename")) { rename() }
        .accessibilityAction(named: Text("Delete")) { delete() }
        .accessibilityAction(named: Text("Pinned facts")) { if savePinned != nil { editingPinned = true } }
        .accessibilityAction(named: Text(segment.archived ? "Unarchive" : "Archive")) { toggleArchive?() }
    }
}
