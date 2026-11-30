import RDesign
import RStore
import RSync
import SwiftUI

/// The chat list: the main chat, side chats, archived ones, search and how sync is doing.
/// It is the sidebar column when there is width for one and the panel beneath the page card when there is not, and it slides the card back when a choice is made.
struct SidebarScreen: View {
    private typealias Chat = ChatsModel.Summary

    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    /// The query `app.chats.results` answers, so "no chats found" is not said while a search is still running.
    @State private var settled = ""
    @State private var showsArchived = false
    @State private var renaming = false
    @State private var renamingID = ""
    @State private var newTitle = ""
    @State private var deletingID: String?
    @FocusState private var searchFocused: Bool

    private static let debounce = Duration.milliseconds(250)
    /// Lets the card finish sliding before the keyboard rises over the list.
    private static let focusDelay = Duration.milliseconds(350)
    /// The side inset the header, search field and chat rows share, so a row's highlight lines up with the field above it.
    fileprivate static let edge = RickSpacing.lg
    private static let rowInsets = EdgeInsets(top: RickSpacing.hair, leading: edge, bottom: RickSpacing.hair, trailing: edge)

    private var searching: Bool { !query.allSatisfy(\.isWhitespace) }

    var body: some View {
        VStack(spacing: 0) {
            header
            searchField
            chatList
            footer
        }
        .toolbar(.hidden, for: .navigationBar)
        .task { await app.chats.refresh() }
        .task(id: query) { await search() }
        .task(id: app.focusesChatSearch) {
            guard app.focusesChatSearch else { return }
            try? await Task.sleep(for: Self.focusDelay)
            searchFocused = true
            app.focusesChatSearch = false
        }
        .confirmationDialog("Delete this chat?", isPresented: Binding { deletingID != nil } set: { if !$0 { deletingID = nil } }, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { if let id = deletingID { Task { await app.deleteChat(id) } } }
        } message: {
            Text("This can't be undone.")
        }
        .alert("Rename chat", isPresented: $renaming) {
            TextField("Title", text: $newTitle)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { rename() }
                .disabled(newTitle.allSatisfy(\.isWhitespace))
        }
    }

    // MARK: top

    private var header: some View {
        Text("Chats")
            .font(.rickDisplay)
            .foregroundStyle(Color.rickTextPrimary)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Self.edge)
            .padding(.vertical, RickSpacing.sm)
    }

    private var searchField: some View {
        HStack(spacing: RickSpacing.sm) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.rickTextTertiary).accessibilityHidden(true)
            TextField("Search chats", text: $query)
                .font(.rickBody)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .focused($searchFocused)
            if !query.isEmpty { SidebarIconButton(systemName: "xmark.circle.fill", label: "Clear search") { query = "" } }
        }
        .padding(.leading, RickSpacing.md)
        .frame(minHeight: RickSize.hitTarget)
        .background(Color.rickSurface, in: RoundedRectangle(cornerRadius: RickRadius.pill, style: .continuous))
        .padding(.horizontal, Self.edge)
        .padding(.bottom, RickSpacing.sm)
    }

    /// Debounced by cancellation: typing again cancels this task before it searches.
    private func search() async {
        if searching {
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
        }
        await app.chats.search(query)
        if !Task.isCancelled { settled = query }
    }

    // MARK: list

    private var chatList: some View {
        List {
            if searching { found } else { sections }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private var found: some View {
        ForEach(app.chats.results) { row($0) }
        if settled == query, app.chats.results.isEmpty { note("No chats found.") }
    }

    @ViewBuilder
    private var sections: some View {
        let chats = app.chats
        let mainSelected = app.thread.segmentID == chats.main?.id
        Section {
            ChatListRow(title: Text("Main chat"), preview: chats.main?.preview ?? "", date: chats.main?.lastActivityAt, selected: mainSelected) { if mainSelected { close() } else { open(nil) } }
                .listRowInsets(Self.rowInsets)
                .listRowSeparator(.hidden)
        }
        if !chats.pinned.isEmpty {
            Section {
                ForEach(chats.pinned) { row($0) }
            } header: {
                Text("Pinned").textCase(.uppercase).tracking(0.5).font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary).accessibilityAddTraits(.isHeader)
                    .padding(.leading, RickSpacing.md)
                    .textCase(nil)
            }
        }
        Section {
            ForEach(chats.sideChats) { row($0) }
            if chats.sideChats.isEmpty, chats.pinned.isEmpty { note("No side chats yet.") }
            if chats.truncated { note("Showing the newest \(ChatsModel.sideChatLimit). Search to find older chats.") }
        } header: {
            HStack(spacing: RickSpacing.sm) {
                Text("Side chats").textCase(.uppercase).tracking(0.5).font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary).accessibilityAddTraits(.isHeader)
                Spacer(minLength: RickSpacing.sm)
                SidebarIconButton(systemName: "plus", label: "New side chat") { startSideChat() }
            }
            .padding(.leading, RickSpacing.md)
            .textCase(nil)
        }
        if !chats.archived.isEmpty {
            Section {
                if showsArchived { ForEach(chats.archived) { row($0) } }
            } header: {
                archivedHeader(count: chats.archived.count)
            }
        }
    }

    private func archivedHeader(count: Int) -> some View {
        let value: LocalizedStringKey = showsArchived ? "Expanded" : "Collapsed"
        return Button {
            withAnimation(RickMotion.animation(.value, reduceMotion: reduceMotion)) { showsArchived.toggle() }
        } label: {
            HStack(spacing: RickSpacing.sm) {
                Text("Archived").font(.rickCaptionMedium)
                Text("\(count)").font(.rickCaption).monospacedDigit()
                Spacer(minLength: RickSpacing.sm)
                Image(systemName: "chevron.forward").font(.rickGlyph).rotationEffect(.degrees(showsArchived ? 90 : 0)).flipsForRightToLeftLayoutDirection(true)
            }
            .foregroundStyle(Color.rickTextSecondary)
            .frame(minHeight: RickSize.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, RickSpacing.md)
        .textCase(nil)
        .accessibilityValue(value)
        .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.rickCaption)
            .foregroundStyle(Color.rickTextTertiary)
            .padding(.horizontal, RickSpacing.md)
            .listRowInsets(Self.rowInsets)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    private func row(_ chat: Chat) -> some View {
        ChatListRow(title: Self.title(of: chat), preview: chat.preview, date: chat.lastActivityAt, selected: app.thread.segmentID == chat.id) { open(chat.id) }
            .listRowInsets(Self.rowInsets)
            .listRowSeparator(.hidden)
            .swipeActions(edge: .leading, allowsFullSwipe: false) { actions(for: chat) }
            .contextMenu { actions(for: chat) }
    }

    private static func title(of chat: Chat) -> Text {
        if let title = chat.title, !title.isEmpty { Text(verbatim: title) } else if chat.side { Text("New chat") } else { Text("Main chat") }
    }

    // MARK: choices

    /// On the leading edge of a row, so its swipe never meets a swipe of the page card toward its own edge.
    @ViewBuilder
    private func actions(for chat: Chat) -> some View {
        Button {
            app.choose {
                newTitle = chat.title ?? ""
                renamingID = chat.id
                renaming = true
            }
        } label: { Label("Rename", systemImage: "pencil") }
        if chat.side {
            Button { app.choose { Task { await app.chats.setPinned(chat.id, !chat.pinned) } } } label: { Label(chat.pinned ? "Unpin" : "Pin", systemImage: chat.pinned ? "pin.slash" : "pin") }
        }
        if chat.archived {
            Button { app.choose { Task { await app.chats.setArchived(chat.id, false) } } } label: { Label("Unarchive", systemImage: "tray.and.arrow.up") }
        } else {
            Button { app.choose { Task { await app.chats.setArchived(chat.id, true) } } } label: { Label("Archive", systemImage: "archivebox") }
        }
        Button(role: .destructive) { app.choose { deletingID = chat.id } } label: { Label("Delete", systemImage: "trash") }
    }

    private func rename() {
        let (id, title) = (renamingID, newTitle.trimmingCharacters(in: .whitespacesAndNewlines))
        Task { await app.chats.rename(id, to: title) }
    }

    private func close() {
        if sizeClass == .compact { app.openSide = nil }
    }

    /// Nil is the main chat.
    private func open(_ id: String?) {
        close()
        Task { if let id { await app.thread.show(segment: id) } else { await app.thread.showMain() } }
    }

    private func startSideChat() {
        Task {
            guard let id = await app.chats.newSideChat() else { return }
            close()
            await app.thread.show(segment: id)
        }
    }

    // MARK: bottom

    private var footer: some View {
        HStack(spacing: RickSpacing.md) {
            SyncLine().frame(maxWidth: .infinity, alignment: .leading)
            ComposeButton { startSideChat() }
        }
        .padding(.horizontal, RickSpacing.lg)
        .padding(.vertical, RickSpacing.sm)
        .overlay(alignment: .top) { Rectangle().fill(Color.rickStroke).frame(height: RickSize.hairline) }
    }
}

/// How sync is doing, in one line that runs a sync when tapped. Its own view, so a status change redraws this and not the list.
private struct SyncLine: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if app.sync.canFetch {
            Button { Task { await app.sync.fetchNow() } } label: { line.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityHint(Text("Syncs now"))
        } else {
            line
        }
    }

    private var line: some View {
        let look = app.sync.look
        return Label {
            HStack(spacing: RickSpacing.xxs) {
                Text(verbatim: look.title)
                switch app.sync.status {
                case .idle: if let date = app.sync.lastSynced { RelativeTimeText(date: date) }
                case .error: Text("Tap to try again.")
                default: EmptyView()
                }
            }
        } icon: {
            Image(systemName: look.symbol)
        }
        .font(.rickFootnote)
        .foregroundStyle(Color.rickTextSecondary)
    }
}

private struct ChatListRow: View {
    let title: Text
    let preview: String
    let date: Date?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) { heading; Spacer(minLength: RickSpacing.sm); time }
                    VStack(alignment: .leading, spacing: RickSpacing.hair) { heading; time }
                }
                if !preview.isEmpty { Text(verbatim: preview).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(1) }
            }
            .padding(.horizontal, RickSpacing.md)
            .padding(.vertical, RickSpacing.sm)
            .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(
            RoundedRectangle(cornerRadius: RickRadius.attach, style: .continuous)
                .fill(selected ? Color.rickSurfaceActive : Color.clear)
                .padding(.horizontal, SidebarScreen.edge)
        )
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var heading: some View {
        title.font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).lineLimit(2).multilineTextAlignment(.leading)
    }

    @ViewBuilder
    private var time: some View {
        if let date { RelativeTimeText(date: date) }
    }
}

/// A plain icon button with a touch target all round, for use on the sidebar's own surface.
private struct SidebarIconButton: View {
    let systemName: String
    let label: LocalizedStringKey
    let action: () -> Void
    @ScaledMetric(relativeTo: .body) private var side = RickSize.hitTarget

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.rickClose)
                .foregroundStyle(Color.rickTextSecondary)
                .frame(width: max(side, RickSize.hitTarget), height: max(side, RickSize.hitTarget))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// The accent circle that starts a side chat, a touch target at any text size.
private struct ComposeButton: View {
    let action: () -> Void
    @ScaledMetric(relativeTo: .body) private var side = RickSize.hitTarget

    var body: some View {
        Button(action: action) {
            Image(systemName: "square.and.pencil")
                .font(.rickInputGlyph)
                .foregroundStyle(Color.rickOnAccent)
                .frame(width: max(side, RickSize.hitTarget), height: max(side, RickSize.hitTarget))
                .background(Color.rickAccent, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New side chat")
    }
}
