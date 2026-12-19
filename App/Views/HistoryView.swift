import RChat
import RStore
import SwiftUI

/// Chat-switcher state that outlives the view, so a tab switch keeps the search.
@MainActor @Observable
final class HistoryUIState {
    var query = ""
    var browser: HistoryBrowser?
    var archivedOpen = false
    /// ⌘N asked for a new side chat; the list opens its name field and clears this.
    var newSideChatRequested = false
    /// ⌘F asked for the search field; the list focuses it and clears this.
    var findRequested = false
    /// Opens Activity > Memory. Set by the notch, which owns the tabs.
    @ObservationIgnored var showMemory: () -> Void = {}
}

/// The chat switcher: the main chat first, then the side chats, newest activity first, with a search over both.
/// Tapping a row makes that chat the live one.
struct HistoryView: View {
    let chat: ChatStore
    let inbox: DelegateInbox
    @Bindable var ui: HistoryUIState
    var onDelete: (String) -> Void = { _ in }
    /// Makes the chat with this id the live one.
    var onSwitch: (String) -> Void = { _ in }
    /// Goes back to the live chat.
    var onShowLive: () -> Void = {}
    /// Opens Activity, where a side chat's running tasks are.
    var onShowActivity: () -> Void = {}
    @Environment(\.rickContentHidden) private var hidden
    /// Typed or confirmed in the list itself: a system dialog would pop at the screen's bottom and the notch would close.
    enum Inline: Equatable {
        case newSideChat
        case rename(String)
        case delete(String)

        /// The list row that holds the editor, which scrolls into view. The new side chat's editor sits above the list.
        var revealID: String? {
            switch self {
            case .newSideChat: nil
            case .rename(let id), .delete(let id): id
            }
        }
    }
    @State private var inline: Inline?
    @State private var nameText = ""
    @State private var searchFocus = 0
    @FocusState private var focusedRow: String?
    @State private var factsText = ""
    @ScaledMetric(relativeTo: .body) private var searchMin = 140
    @Environment(\.settingsReport) private var report
    @Environment(\.notchHost) private var host

    /// The list loads while it shows, and again each time it comes back into view.
    private struct Load: Equatable {
        let query: String
        let hidden: Bool
    }

    private var sessions: SessionManager { chat.sessions }

    var body: some View {
        conversationList
            .overlay(alignment: .bottom) {
                if let error = ui.browser?.failure {
                    StatusLabel(text: "\(error)", tone: .error).padding(RickSpacing.sm)
                }
            }
            .rickAnimation(RickMotion.content, value: inline)
            .holdsNotchOpen(inline != nil)
            .onChange(of: ui.newSideChatRequested, initial: true) { _, requested in
                guard requested else { return }
                ui.newSideChatRequested = false
                beginNewSideChat()
            }
            .onChange(of: ui.findRequested, initial: true) { _, requested in
                guard requested else { return }
                ui.findRequested = false
                searchFocus += 1
            }
            .task(id: Load(query: ui.query, hidden: hidden)) {
                guard !hidden else { return }
                if !ui.query.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                guard !Task.isCancelled else { return }
                let browser = ui.browser ?? HistoryBrowser(sessions: sessions)
                ui.browser = browser
                await browser.show(query: ui.query)
            }
    }

    private func title(for segment: SessionManager.SegmentSummary) -> String {
        segment.side ? segment.title ?? (segment.preview.isEmpty ? String(localized: "Side chat") : segment.preview) : String(localized: "Main")
    }

    // MARK: - List

    private var searching: Bool { ui.browser?.isSearching == true }
    private var idle: Bool { chat.phase == .idle }

    /// The search takes the row when it fits and a row of its own when the panel is narrow.
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.sm) {
                ListSearchField(title: "Search chats", prompt: "Search conversations", text: $ui.query, focusTick: searchFocus).frame(minWidth: searchMin)
                newSideChatButton
            }
            VStack(alignment: .trailing, spacing: RickSpacing.sm) {
                ListSearchField(title: "Search chats", prompt: "Search conversations", text: $ui.query, focusTick: searchFocus)
                newSideChatButton
            }
        }
    }

    private var newSideChatButton: some View {
        NewSideChatButton(busy: !idle, action: beginNewSideChat).disabled(!idle)
    }

    private func beginNewSideChat() {
        nameText = ""
        factsText = ""
        inline = .newSideChat
    }

    private func createSideChat() {
        let title = nameText, facts = PinnedFacts.lines(factsText)
        inline = nil
        Task {
            do {
                let id = try await sessions.createSideChat(title: title, facts: facts)
                await ui.browser?.show(query: ui.query)
                onSwitch(id)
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

    /// The live chat is only removed between runs: `onDelete` clears the transcript then, and a delete mid-run would leave it on screen with no stored chat behind it.
    private func delete(_ segment: SessionManager.SegmentSummary) {
        let wasLive = segment.id == chat.activeSegmentID
        guard idle || !wasLive else { return }
        inline = nil
        Task {
            do {
                try await sessions.deleteSegment(segment.id)
                onDelete(segment.id)
                ui.browser?.remove(segment.id)
                if wasLive { onShowLive() }
            } catch { report.fail(ChatStore.storageFailure(error)) }
        }
    }

    private func beginRename(_ segment: SessionManager.SegmentSummary) {
        nameText = segment.title ?? ""
        inline = .rename(segment.id)
    }

    @ViewBuilder
    private var conversationList: some View {
        VStack(spacing: RickSpacing.md) {
            header
            if inline == .newSideChat {
                InlineNameRow(placeholder: "Topic", confirmTitle: "Create", name: $nameText, facts: $factsText, confirm: createSideChat, cancel: { inline = nil })
            }
            chatSections
        }
        .task(id: hidden) {
            guard !hidden else { return }
            await ChangeFeed.follow([.rickTasksChanged]) { await inbox.refresh() }
        }
    }

    @ViewBuilder
    private var chatSections: some View {
        let browser = ui.browser
        let matches = browser?.entries ?? []
        let sides = browser?.sideEntries ?? []
        let order = searching ? matches.map(\.id) : ["main"] + sides.filter { !$0.summary.archived }.map(\.id) + (ui.archivedOpen ? sides.filter { $0.summary.archived }.map(\.id) : [])
        let runningIn = sides.isEmpty ? [:] : inbox.rows(.running).reduce(into: [String: Int]()) { counts, record in record.conversation.map { counts[$0, default: 0] += 1 } }
        ScrollViewReader { scroller in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                    if let browser, browser.isLoaded {
                        if searching {
                            if matches.isEmpty { RickEmptyState(symbol: "magnifyingglass", title: "No matches") }
                            ForEach(matches) { card($0, running: runningIn[$0.id] ?? 0) }
                            if browser.hasMore { Color.clear.frame(height: RickSize.hairline).onAppear { browser.loadMore() } }
                        } else {
                            mainRow(browser.main)
                            if sides.isEmpty {
                                RickEmptyState(symbol: "bubble.left.and.bubble.right", title: "No side chats yet", message: "A side chat keeps one topic apart from your main chat.")
                            }
                            sideChatSection(sides.filter { !$0.summary.archived }, title: "Side chats", runningIn: runningIn)
                            archivedSection(sides.filter { $0.summary.archived }, runningIn: runningIn)
                        }
                    } else {
                        RickLoading(slow: String(localized: "Your chats are taking a while to load.")) { Task { await ui.browser?.show(query: ui.query) } }
                            .padding(.vertical, RickSpacing.lg)
                    }
                }
                .padding(.vertical, RickSpacing.md)
            }
            .contentMargins(.bottom, host?.listBottomInset ?? RickSize.fadeEdge, for: .scrollContent)
            .scrollIndicators(.hidden)
            .rickScrollEdges()
            .onChange(of: inline) { _, now in
                guard let id = now?.revealID else { return }
                withAnimation(RickMotion.content) { scroller.scrollTo(id) }
            }
            .onKeyPress(.upArrow) { moveFocus(-1, in: order, scroller) }
            .onKeyPress(.downArrow) { moveFocus(1, in: order, scroller) }
        }
    }

    /// Moves the keyboard focus one row along `order`, which the list shows top to bottom.
    private func moveFocus(_ step: Int, in order: [String], _ scroller: ScrollViewProxy) -> KeyPress.Result {
        guard let at = focusedRow.flatMap(order.firstIndex(of:)) else { return .ignored }
        let next = order[min(max(at + step, 0), order.count - 1)]
        focusedRow = next
        scroller.scrollTo(next)
        return .handled
    }

    /// Always first. Before any message is stored it has no chat behind it, and a tap just goes back to the live chat.
    @ViewBuilder
    private func mainRow(_ main: SessionManager.SegmentSummary?) -> some View {
        let current = chat.activeSegmentID == nil || main?.id == chat.activeSegmentID || main == nil
        ConversationCard(title: String(localized: "Main"), segment: main, live: current ? chat : nil, isCurrent: current, switchable: idle || current,
                         open: { if let main, !current, idle { onSwitch(main.id) } else { onShowLive() } })
            .focused($focusedRow, equals: "main")
            .id(main?.id)
    }

    private func sectionHeader(_ title: LocalizedStringKey) -> some View {
        RickSectionHeader(title: title).padding(.top, RickSpacing.xs)
    }

    @ViewBuilder
    private func sideChatSection(_ entries: [HistoryBrowser.Entry], title: LocalizedStringKey, runningIn: [String: Int]) -> some View {
        if !entries.isEmpty {
            Section {
                ForEach(entries) { card($0, running: runningIn[$0.id] ?? 0) }
            } header: { sectionHeader(title) }
        }
    }

    /// Closed until opened, so a long archive never pushes the live side chats away.
    @ViewBuilder
    private func archivedSection(_ entries: [HistoryBrowser.Entry], runningIn: [String: Int]) -> some View {
        if !entries.isEmpty {
            Section {
                if ui.archivedOpen { ForEach(entries) { card($0, running: runningIn[$0.id] ?? 0) } }
            } header: {
                RickSectionHeader(title: "Archived (\(entries.count))", isExpanded: $ui.archivedOpen).padding(.top, RickSpacing.xs)
            }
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

    private func togglePin(_ segment: SessionManager.SegmentSummary) {
        Task {
            do {
                try await sessions.setPinned(!segment.pinned, for: segment.id)
                ui.browser?.setPinned(segment.id, !segment.pinned)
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
        let segment = entry.summary
        let current = segment.id == chat.activeSegmentID
        switch inline {
        case .rename(entry.id):
            InlineNameRow(placeholder: "Title", confirmTitle: "Rename", name: $nameText, confirm: { rename(segment) }, cancel: { inline = nil })
                .padding(.bottom, RickSize.fadeEdge)
        case .delete(entry.id):
            InlineDeleteRow(title: title(for: segment), confirm: { delete(segment) }, cancel: { inline = nil })
                .padding(.bottom, RickSize.fadeEdge)
        default:
            ConversationCard(
                title: title(for: segment),
                segment: segment,
                live: current ? chat : nil,
                snippet: entry.hit.map { Self.highlighted($0.snippet) },
                isCurrent: current,
                switchable: idle || current,
                open: { if current { onShowLive() } else if idle { onSwitch(segment.id) } },
                rename: segment.side ? { beginRename(segment) } : nil,
                delete: segment.side && (idle || !current) ? { inline = .delete(segment.id) } : nil,
                running: segment.side ? running : 0,
                showRunning: onShowActivity,
                toggleArchive: segment.side ? { toggleArchive(segment) } : nil,
                togglePin: segment.side ? { togglePin(segment) } : nil,
                savePinned: segment.side ? { facts in savePinned(facts, for: segment) } : nil
            )
            .focused($focusedRow, equals: entry.id)
            .id(entry.id)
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
}

/// A chat in the switcher: its title, the last line, and when it last moved. The live chat reads its own transcript, which a streaming reply changes many times a second, so only this row redraws for that.
private struct ConversationCard: View {
    let title: String
    /// Nil for the main chat before anything is stored.
    let segment: SessionManager.SegmentSummary?
    /// The store of the live chat; its newest line stands in for the stored preview.
    var live: ChatStore? = nil
    var snippet: AttributedString? = nil
    var isCurrent = false
    /// False while a reply is being written: opening another chat waits for it.
    var switchable = true
    let open: () -> Void
    /// Management is for side chats; nil for the main chat.
    var rename: (() -> Void)? = nil
    var delete: (() -> Void)? = nil
    /// Background tasks of a side chat that are still working.
    var running = 0
    var showRunning: () -> Void = {}
    var toggleArchive: (() -> Void)? = nil
    var togglePin: (() -> Void)? = nil
    var savePinned: (([String]) -> Void)? = nil

    @State private var isHovering = false
    @State private var editingPinned = false

    private var lastLine: String? {
        let text = live?.messages.last { !$0.text.isEmpty }?.text ?? segment?.preview
        return text?.split(whereSeparator: \.isNewline).first.map(String.init)
    }

    private var archived: Bool { segment?.archived ?? false }
    private var pinned: Bool { segment?.pinned ?? false }

    var body: some View {
        Button(action: open) {
            HStack(spacing: RickSpacing.md) {
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    HStack(spacing: RickSpacing.xs) {
                        if isCurrent {
                            Circle().fill(Color.rickAccent).frame(width: RickSize.dot, height: RickSize.dot)
                                .accessibilityLabel("Current chat")
                        }
                        Text(title)
                            .font(.rickBody.weight(.medium))
                            .foregroundStyle(Color.rickTextPrimary)
                            .lineLimit(1)
                        if pinned {
                            Image(systemName: "pin.fill").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary).accessibilityLabel("Pinned")
                        }
                    }
                    if let snippet {
                        Text(snippet)
                            .font(.rickCaption)
                            .foregroundStyle(Color.rickTextSecondary)
                            .lineLimit(2)
                    } else if let lastLine {
                        Text(lastLine)
                            .font(.rickCaption)
                            .foregroundStyle(Color.rickTextSecondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: RickSpacing.xs) {
                        if let segment { Text(segment.lastActivityAt.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))) }
                        if running > 0 {
                            Button("\(running) running", action: showRunning)
                                .buttonStyle(.rick(.ghost, size: .bare))
                                .foregroundStyle(Color.rickLink)
                                .pointerStyle(.link)
                                .accessibilityHint("Shows the running tasks in Activity")
                        }
                        if let pinned = segment?.pinnedFacts.count, pinned > 0 { Text("\(pinned) pinned") }
                    }
                    .font(.rickFootnote)
                    .monospacedDigit()
                    .foregroundStyle(Color.rickTextTertiary)
                }
                Spacer()

                // Hover-revealed management, mirrored in the context menu and the accessibility actions.
                if isHovering {
                    HStack(spacing: RickSpacing.hair) {
                        if let togglePin { IconAction(symbol: pinned ? "pin.slash" : "pin.fill", label: pinned ? "Unpin chat" : "Pin chat", action: togglePin) }
                        if savePinned != nil { IconAction(symbol: "pin", label: "Pinned facts") { editingPinned = true } }
                        if let rename { IconAction(symbol: "pencil", label: "Rename conversation", action: rename) }
                        if let toggleArchive {
                            IconAction(symbol: archived ? "tray.and.arrow.up" : "archivebox", label: archived ? "Unarchive side chat" : "Archive side chat", action: toggleArchive)
                        }
                        if let delete { IconAction(symbol: "trash", label: "Delete conversation", action: delete) }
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
        .background(
            RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
                .fill(isHovering ? Color.rickSurfaceHover : Color.rickSurface)
                .strokeBorder(Color.rickStroke, lineWidth: RickSize.hairline)
        )
        .contextMenu {
            if let togglePin { Button(pinned ? "Unpin" : "Pin", action: togglePin) }
            if let rename { Button("Rename…", action: rename) }
            if savePinned != nil { Button("Pinned facts…") { editingPinned = true } }
            if let toggleArchive { Button(archived ? "Unarchive" : "Archive", action: toggleArchive) }
            if let delete { Button("Delete", role: .destructive, action: delete) }
        }
        .heldPopover(isPresented: $editingPinned) {
            PinnedFactsEditor(facts: segment?.pinnedFacts ?? [], save: { savePinned?($0); editingPinned = false }, cancel: { editingPinned = false })
        }
        .tracksHover($isHovering)
        .focusable()
        .onKeyPress(.return) { open(); return .handled }
        .onKeyPress(keys: [.delete, .deleteForward]) { _ in
            guard let delete else { return .ignored }
            delete()
            return .handled
        }
        .opacity(switchable ? 1 : RickOpacity.dimmed)
        .help(switchable ? "" : String(localized: "Available when Rick finishes its reply"))
        .accessibilityAction(named: Text(pinned ? "Unpin" : "Pin")) { togglePin?() }
        .accessibilityAction(named: Text("Rename")) { rename?() }
        .accessibilityAction(named: Text("Delete")) { delete?() }
        .accessibilityAction(named: Text("Pinned facts")) { if savePinned != nil { editingPinned = true } }
        .accessibilityAction(named: Text(archived ? "Unarchive" : "Archive")) { toggleArchive?() }
    }
}
