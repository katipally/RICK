import RChat
import RStore
import SwiftUI

/// History state that outlives the view, so a tab switch keeps the search, the open conversation and its place.
/// `selected` is also what the tray reads to offer "Continue".
@MainActor @Observable
final class HistoryUIState {
    var query = ""
    var browser: HistoryBrowser?
    var selected: SessionManager.SegmentSummary?
    var detail: HistoryFeed?
    var detailPosition = ScrollPosition(edge: .bottom)
    var section = HistorySection.chats
    /// The task a notification opened, shown expanded in Tasks.
    var focusedTask: String?
    /// Opens the Memory section of Time Travel. Set by the notch, which owns the tabs.
    @ObservationIgnored var showMemory: () -> Void = {}
    /// Shows a Time Travel frame on the timeline. Set by the notch, which owns the tabs.
    @ObservationIgnored var showFrame: (Int64) -> Void = { _ in }

    func closeDetail() { selected = nil; detail = nil }
}

/// Full chat history: every past conversation (session segment) is one chat.
/// The list pages in as it scrolls and searches message text; opening a conversation
/// pages through its exchange with the same rows as the live transcript.
struct HistoryView: View {
    let sessions: SessionManager
    @Bindable var ui: HistoryUIState
    var onDelete: (String) -> Void = { _ in }
    /// "Continue this conversation": reopens the segment in Home.
    var onContinue: ((String) -> Void)? = nil
    var onNewChat: () -> Void = {}
    @State private var detailKeeper = PrependKeeper()
    /// The message a search result opened, scrolled into view once the page arrives.
    @State private var focusedMessageID: String?
    @State private var renaming: SessionManager.SegmentSummary?
    @State private var renameText = ""
    @State private var operationError: String?
    @State private var pendingDelete: SessionManager.SegmentSummary?

    var body: some View {
        VStack(spacing: RickSpacing.md) {
            Button(action: onNewChat) {
                Label("New Chat", systemImage: "square.and.pencil")
                    .font(.rickRow)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(RickSpacing.md)
                    .contentShape(RoundedRectangle(cornerRadius: RickRadius.card))
            }
            .buttonStyle(.plain)
            .background(Color.rickSurface, in: .rect(cornerRadius: RickRadius.card))
            .keyboardShortcut("n", modifiers: .command)
            .help("Start a new conversation (⌘N)")

            ZStack {
                if let selected = ui.selected {
                    conversationDetail(selected)
                        .transition(.opacity)
                } else {
                    conversationList
                        .transition(.opacity)
                }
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

    @ViewBuilder
    private var conversationList: some View {
        VStack(spacing: RickSpacing.md) {
            searchField
            if let browser = ui.browser, browser.isLoaded {
                if browser.entries.isEmpty {
                    RickEmptyState(symbol: browser.isSearching ? "magnifyingglass" : "clock.arrow.circlepath",
                                   title: browser.isSearching ? "No matches" : "No conversations yet")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                            ForEach(browser.entries) { entry in
                                ConversationCard(
                                    segment: entry.summary,
                                    snippet: entry.hit.map { Self.highlighted($0.snippet) },
                                    open: { open(entry.summary, focus: entry.hit) },
                                    rename: {
                                        renameText = entry.summary.title ?? ""
                                        renaming = entry.summary
                                    },
                                    delete: { pendingDelete = entry.summary },
                                    continueAction: onContinue.map { handler in { handler(entry.id) } }
                                )
                            }
                            if browser.hasMore {
                                Color.clear.frame(height: 1).onAppear { browser.loadMore() }
                            }
                        }
                        .padding(.vertical, RickSpacing.md)
                    }
                    .scrollIndicators(.hidden)
                    .mask {
                        VStack(spacing: 0) {
                            Rectangle()
                            LinearGradient.rickFade(from: 1, to: 0.1)
                                .frame(height: RickSize.fadeEdge)
                        }
                    }
                }
            } else {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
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
                Spacer()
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
                    .mask {
                        VStack(spacing: 0) {
                            LinearGradient.rickFade(from: 0.05, to: 1)
                                .frame(height: RickSize.fadeEdge)
                            Rectangle()
                            LinearGradient.rickFade(from: 1, to: 0.1)
                                .frame(height: RickSize.fadeEdge)
                        }
                    }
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
    let open: () -> Void
    let rename: () -> Void
    let delete: () -> Void
    var continueAction: (() -> Void)? = nil

    @State private var isHovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: RickSpacing.md) {
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(segment.title ?? (segment.preview.isEmpty ? String(localized: "Conversation") : segment.preview))
                        .font(.rickBody.weight(.medium))
                        .foregroundStyle(Color.rickTextPrimary)
                        .lineLimit(1)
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
                Button("Continue in Home", action: continueAction)
            }
            Button("Rename…", action: rename)
            Button("Delete", role: .destructive, action: delete)
        }
        .onHover { hovering in
            withAnimation(RickMotion.micro) { isHovering = hovering }
        }
    }
}
