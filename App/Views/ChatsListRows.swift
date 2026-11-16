import RChat
import RStore
import SwiftUI

/// A side chat's pinned facts as typed: one per line. The store keeps at most `maxPinnedFacts`, each cut to `maxFactCharacters`.
enum PinnedFacts {
    static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// The 1-based number of the first line the store would cut.
    static func firstTooLong(_ lines: [String]) -> Int? { lines.firstIndex { $0.count > SessionManager.maxFactCharacters }.map { $0 + 1 } }

    static func isValid(_ text: String) -> Bool {
        let lines = lines(text)
        return lines.count <= SessionManager.maxPinnedFacts && firstTooLong(lines) == nil
    }
}

/// How many facts are typed, and which line is too long, so nothing is cut silently.
struct PinnedFactsFeedback: View {
    let text: String

    var body: some View {
        let lines = PinnedFacts.lines(text)
        let over = lines.count > SessionManager.maxPinnedFacts
        VStack(alignment: .leading, spacing: RickSpacing.hair) {
            Text("\(lines.count)/\(SessionManager.maxPinnedFacts) facts").foregroundStyle(over ? Color.rickError : Color.rickTextTertiary)
            if let line = PinnedFacts.firstTooLong(lines) {
                Text("Line \(line) is \(lines[line - 1].count)/\(SessionManager.maxFactCharacters) characters").foregroundStyle(Color.rickError)
            }
        }
        .font(.rickFootnote).monospacedDigit()
        .accessibilityElement(children: .combine)
    }
}

/// Edits a side chat's pinned facts.
struct PinnedFactsEditor: View {
    let save: ([String]) -> Void
    let cancel: () -> Void
    @State private var text: String

    init(facts: [String], save: @escaping ([String]) -> Void, cancel: @escaping () -> Void) {
        _text = State(initialValue: facts.joined(separator: "\n"))
        self.save = save
        self.cancel = cancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text("Pinned facts").font(.rickTitle).accessibilityAddTraits(.isHeader)
            Text("One per line. Rick reads them at the start of every turn in this side chat. Up to \(SessionManager.maxPinnedFacts), \(SessionManager.maxFactCharacters) characters each.")
                .font(.rickCaption).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text).font(.rickBody).writingToolsBehavior(.complete).frame(height: RickSize.editor)
            HStack(alignment: .top) {
                PinnedFactsFeedback(text: text)
                Spacer(minLength: 0)
                Button("Cancel", action: cancel).buttonStyle(.rick(.secondary, size: .compact))
                Button("Save") { save(PinnedFacts.lines(text)) }
                    .buttonStyle(.rick(.primary, size: .compact))
                    .disabled(!PinnedFacts.isValid(text))
            }
        }
        .padding(RickSpacing.lg)
        .frame(width: RickSize.sheetMin)
    }
}

/// A name typed in the list itself, for a new side chat or a rename; a system alert would pop at the screen's bottom and the notch would close.
struct InlineNameRow: View {
    let placeholder: LocalizedStringResource
    let confirmTitle: LocalizedStringKey
    @Binding var name: String
    /// Optional pinned facts, typed with the name; nil for a rename.
    var facts: Binding<String>? = nil
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickTextField(placeholder, text: $name, focusOnAppear: true, onSubmit: confirm)
            if let facts {
                RickTextField("Pinned facts, one per line (optional)", text: facts, lines: 1...4)
                PinnedFactsFeedback(text: facts.wrappedValue)
            }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                Button("Cancel", action: cancel).buttonStyle(.rick(.secondary, size: .compact)).keyboardShortcut(.cancelAction)
                Button(confirmTitle, action: confirm).buttonStyle(.rick(.primary, size: .compact)).disabled(!(facts.map { PinnedFacts.isValid($0.wrappedValue) } ?? true))
            }
        }
        .rickCard(.tile)
    }
}

/// Asks in the list itself before a chat is deleted.
struct InlineDeleteRow: View {
    let title: String
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text("Delete “\(title)”?").font(.rickBody.weight(.medium)).foregroundStyle(Color.rickTextPrimary).lineLimit(2)
            Text("The conversation and its messages are removed for good.").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                Button("Cancel", action: cancel).buttonStyle(.rick(.secondary, size: .compact)).keyboardShortcut(.cancelAction)
                Button("Delete", role: .destructive, action: confirm).buttonStyle(.rick(.destructive, size: .compact))
            }
        }
        .rickCard(.tile)
        .accessibilityElement(children: .contain)
    }
}

/// The chat the panel is live on, pinned at the top of the list; a tap goes back to it.
/// A side chat gets the same management as its card: pinned facts, rename, archive.
struct CurrentChatRow: View {
    let title: String
    let messageCount: Int
    let open: () -> Void
    var rename: (() -> Void)? = nil
    /// Asks to delete this chat; nil while a reply is being written, since the live transcript cannot be removed mid-run.
    var delete: (() -> Void)? = nil
    var toggleArchive: (() -> Void)? = nil
    var archived = false
    /// Saves the pinned facts of a side chat; nil for any other chat.
    var savePinned: (([String]) -> Void)? = nil
    var pinnedFacts: [String] = []
    @State private var isHovering = false
    @State private var editingPinned = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: RickSpacing.md) {
                Circle().fill(Color.rickAccent).frame(width: RickSize.dot, height: RickSize.dot).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(title).font(.rickBody.weight(.medium)).foregroundStyle(Color.rickTextPrimary).lineLimit(1)
                    HStack(spacing: RickSpacing.xs) {
                        Text("\(messageCount) messages")
                        if !pinnedFacts.isEmpty {
                            Text("·")
                            Text("\(pinnedFacts.count) pinned")
                        }
                    }
                    .font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary)
                }
                Spacer(minLength: 0)
                if isHovering {
                    HStack(spacing: RickSpacing.hair) {
                        if savePinned != nil { IconAction(symbol: "pin", label: "Pinned facts") { editingPinned = true } }
                        if let rename { IconAction(symbol: "pencil", label: "Rename conversation", action: rename) }
                        if let toggleArchive { IconAction(symbol: archived ? "tray.and.arrow.up" : "archivebox", label: archived ? "Unarchive side chat" : "Archive side chat", action: toggleArchive) }
                        if let delete { IconAction(symbol: "trash", label: "Delete conversation", action: delete) }
                    }
                    .transition(.opacity)
                }
                Image(systemName: "chevron.right").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary)
            }
            .padding(RickSpacing.md)
            .contentShape(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .background(
            RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
                .fill(Color.rickAccent.opacity(isHovering ? RickOpacity.tint : RickOpacity.wash))
                .strokeBorder(Color.rickAccent.opacity(RickOpacity.edge), lineWidth: RickSize.hairline)
        )
        .contextMenu {
            if savePinned != nil { Button("Pinned facts…") { editingPinned = true } }
            if let rename { Button("Rename…", action: rename) }
            if let toggleArchive { Button(archived ? "Unarchive" : "Archive", action: toggleArchive) }
            if let delete { Button("Delete", role: .destructive, action: delete) }
        }
        .heldPopover(isPresented: $editingPinned) {
            PinnedFactsEditor(facts: pinnedFacts, save: { savePinned?($0); editingPinned = false }, cancel: { editingPinned = false })
        }
        .tracksHover($isHovering)
        .accessibilityLabel(Text("Current chat, \(title)"))
        .accessibilityAction(named: Text("Pinned facts")) { if savePinned != nil { editingPinned = true } }
        .accessibilityAction(named: Text("Rename")) { rename?() }
        .accessibilityAction(named: Text(archived ? "Unarchive" : "Archive")) { toggleArchive?() }
        .accessibilityAction(named: Text("Delete")) { delete?() }
    }
}

extension View {
    /// Keeps `isHovering` true while the pointer is over this row. `onHover` reports only crossings, so a row rebuilt under a still pointer
    /// (an inline confirm cancelled, a lazy row scrolled in) would never learn it is hovered; the continuous phase also reports every move over it.
    func tracksHover(_ isHovering: Binding<Bool>) -> some View {
        onContinuousHover { phase in
            let over: Bool
            switch phase {
            case .active: over = true
            case .ended: over = false
            }
            guard over != isHovering.wrappedValue else { return }
            withAnimation(RickMotion.micro) { isHovering.wrappedValue = over }
        }
    }
}

/// A small round glyph button, the hover actions of a chat row.
struct IconAction: View {
    let symbol: String
    let label: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.rickCaptionMedium)
                .foregroundStyle(Color.rickTextSecondary)
                .frame(width: RickSize.iconAction, height: RickSize.iconAction)
                .contentShape(Circle())
        }
        .buttonStyle(.rick(.ghost, size: .bare))
        .pointerStyle(.link)
        .accessibilityLabel(label)
    }
}

/// One delegated task that needs the person or is running, in the chats list; a tap opens its detail.
struct TaskRow: View {
    let inbox: DelegateInbox
    let record: TaskRecord
    let open: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: RickSpacing.md) {
                InboxIcon(inbox: inbox, record: record).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(record.goal).font(.rickBody.weight(.medium)).foregroundStyle(Color.rickTextPrimary).lineLimit(1)
                    Text(InboxText.statusLine(record, inbox: inbox)).font(.rickCaption).foregroundStyle(InboxIcon.statusColor(record, inbox: inbox)).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary)
            }
            .padding(RickSpacing.md)
            .contentShape(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .background(
            RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
                .fill(isHovering ? Color.rickSurfaceHover : Color.rickSurface)
                .strokeBorder(Color.rickStroke, lineWidth: RickSize.hairline)
        )
        .tracksHover($isHovering)
        .accessibilityHint("Shows the plan, timeline and result")
    }
}

/// Starts a side chat: a topic kept apart from the daily chat.
struct NewSideChatButton: View {
    /// A reply is still being written, so the button is off.
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Side chat", systemImage: "bubble.left.and.text.bubble.right").lineLimit(1)
        }
        .buttonStyle(.rick(.secondary, size: .compact))
        .help(busy ? String(localized: "Available when Rick finishes its reply") : String(localized: "Start a side chat for a topic that needs its own place"))
    }
}

/// Starts a fresh conversation; the Chats tab's one ⌘N.
struct NewChatButton: View {
    /// A reply is still being written, so the button is off.
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("New chat", systemImage: "square.and.pencil").lineLimit(1)
        }
        .buttonStyle(.rick(.secondary, size: .compact))
        .keyboardShortcut("n", modifiers: .command)
        .help(busy ? String(localized: "Available when Rick finishes its reply") : String(localized: "Start a new conversation (⌘N)"))
    }
}
