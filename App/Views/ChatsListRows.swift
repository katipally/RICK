import RChat
import RStore
import SwiftUI

extension EnvironmentValues {
    /// Where stored images live, for thumbnails of past messages.
    @Entry var attachmentStore: AttachmentStore?
}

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

/// The search box over a list: a magnifier, the text, and a clear button once something is typed.
struct ListSearchField: View {
    let title: LocalizedStringResource
    let prompt: LocalizedStringResource
    @Binding var text: String
    /// Each change focuses the field: it is rebuilt with focus on appear, since `RickTextField` has no focus request.
    var focusTick = 0

    var body: some View {
        HStack(spacing: RickSpacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextTertiary)
            RickTextField(title, text: $text, prompt: prompt, focusOnAppear: focusTick > 0, bare: true).id(focusTick)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.rickCaption)
                        .foregroundStyle(Color.rickTextTertiary)
                        .contentShape(Circle())
                }
                .buttonStyle(.rick(.ghost, size: .bare))
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .onExitCommand(perform: text.isEmpty ? nil : { text = "" })
        .padding(.horizontal, RickSpacing.md)
        .padding(.vertical, RickSpacing.sm)
        .background(Color.rickSurface, in: .rect(cornerRadius: RickRadius.card))
    }
}

/// Starts a side chat: a topic kept apart from the main chat. ⌘N does the same from anywhere in the panel.
struct NewSideChatButton: View {
    /// A reply is still being written, so the button is off.
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Side chat", systemImage: "plus").lineLimit(1)
        }
        .buttonStyle(.rick(.secondary, size: .compact))
        .help(busy ? String(localized: "Available when Rick finishes its reply") : String(localized: "Start a side chat for a topic that needs its own place (⌘N)"))
    }
}
