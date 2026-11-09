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
    /// Opens the Memory section of Time Travel. Set by the notch, which owns the tabs.
    @ObservationIgnored var showMemory: () -> Void = {}
    /// Shows a Time Travel frame on the timeline. Set by the notch, which owns the tabs.
    @ObservationIgnored var showFrame: (Int64) -> Void = { _ in }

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
    @State private var renaming: SessionManager.SegmentSummary?
    @State private var renameText = ""
    @State private var operationError: String?
    @State private var pendingDelete: SessionManager.SegmentSummary?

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
            if let error = operationError ?? ui.browser?.failure ?? ui.detail?.failure {
                Text(error).font(.rickCaption).foregroundStyle(Color.rickError).padding(RickSpacing.sm)
            }
        }
        .rickAnimation(RickMotion.content, value: ui.selected?.id)
        .task(id: ui.query) {
            if !ui.query.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            let browser = ui.browser ?? HistoryBrowser(sessions: sessions)
            ui.browser = browser
            await browser.show(query: ui.query)
        }
        .alert("Rename conversation", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("Title", text: $renameText)
            Button("Rename") {
                if let segment = renaming {
                    let title = renameText
                    Task {
                        do {
                            try await sessions.rename(segmentID: segment.id, title: title)
                            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                            ui.browser?.rename(segment.id, to: trimmed.isEmpty ? nil : trimmed)
                        } catch { operationError = ChatStore.storageFailure(error) }
                    }
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog(
            "Delete “\(pendingDelete.map(title(for:)) ?? String(localized: "conversation"))”?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let segment = pendingDelete {
                    Task {
                        do {
                            try await sessions.deleteSegment(segment.id)
                            onDelete(segment.id)
                            ui.browser?.remove(segment.id)
                        } catch { operationError = ChatStore.storageFailure(error) }
                    }
                }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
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

    @ViewBuilder
    private var conversationList: some View {
        VStack(spacing: RickSpacing.md) {
            HStack(spacing: RickSpacing.sm) {
                if ui.filter == .tasks { Spacer(minLength: 0) } else { searchField }
                NewChatButton(action: onNewChat).disabled(!idle)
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
            while !hidden, !Task.isCancelled {
                await inbox.refresh()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    @ViewBuilder
    private var chatSections: some View {
        let browser = ui.browser
        let currentID = searching ? nil : chat.activeSegmentID
        let tasks = taskRows(.needsYou) + taskRows(.running)
        if let browser, browser.isLoaded, browser.entries.isEmpty, currentID == nil, tasks.isEmpty {
            RickEmptyState(symbol: browser.isSearching ? "magnifyingglass" : "clock.arrow.circlepath",
                           title: browser.isSearching ? "No matches" : "No conversations yet")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                    if currentID != nil {
                        Section {
                            CurrentChatRow(title: currentTitle, messageCount: chat.messages.count, open: onShowLive)
                        } header: { sectionHeader("Now") }
                    }
                    taskSection(.needsYou, title: "Needs you")
                    taskSection(.running, title: "Running")
                    if let browser, browser.isLoaded {
                        if searching {
                            ForEach(browser.entries) { card($0) }
                        } else {
                            ForEach(browser.grouped(excluding: currentID)) { group in
                                Section {
                                    ForEach(group.entries) { card($0) }
                                } header: { sectionHeader(group.bucket.title) }
                            }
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

    private func card(_ entry: HistoryBrowser.Entry) -> some View {
        let current = entry.id == chat.activeSegmentID
        return ConversationCard(
            segment: entry.summary,
            snippet: entry.hit.map { Self.highlighted($0.snippet) },
            isCurrent: current,
            open: { if current { onShowLive() } else { open(entry.summary, focus: entry.hit) } },
            rename: {
                renameText = entry.summary.title ?? ""
                renaming = entry.summary
            },
            delete: { pendingDelete = entry.summary },
            continueAction: current ? nil : { onContinue(entry.id) }
        )
        .disabled(!idle && !current)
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
                NewChatButton(action: onNewChat).disabled(!idle)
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
    let open: () -> Void
    let rename: () -> Void
    let delete: () -> Void
    var continueAction: (() -> Void)? = nil

    @State private var isHovering = false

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
                    }
                    .font(.rickFootnote)
                    .monospacedDigit()
                    .foregroundStyle(Color.rickTextTertiary)
                }
                Spacer()

                // Hover-revealed management, mirrored in the context menu.
                if isHovering {
                    HStack(spacing: RickSpacing.hair) {
                        Button(action: rename) {
                            Image(systemName: "pencil")
                                .font(.rickCaptionMedium)
                                .foregroundStyle(Color.rickTextSecondary)
                                .frame(width: RickSize.iconAction, height: RickSize.iconAction)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.rick(.ghost, size: .bare))
                        .pointerStyle(.link)
                        .accessibilityLabel("Rename conversation")

                        Button(action: delete) {
                            Image(systemName: "trash")
                                .font(.rickCaptionMedium)
                                .foregroundStyle(Color.rickTextSecondary)
                                .frame(width: RickSize.iconAction, height: RickSize.iconAction)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.rick(.ghost, size: .bare))
                        .pointerStyle(.link)
                        .accessibilityLabel("Delete conversation")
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
            Button("Delete", role: .destructive, action: delete)
        }
        .onHover { hovering in
            withAnimation(RickMotion.micro) { isHovering = hovering }
        }
    }
}
