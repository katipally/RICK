import SwiftUI

/// What the floating glass tray below the notch is showing. One slot, four
/// contents: the Home composer, the "Back to latest" affordance while browsing
/// history, the Stop control while the agent works, and "Continue" for an open
/// History conversation.
enum NotchTrayMode: Equatable {
    case hidden
    case composer
    case stop
    case continueChat
    /// Browsing up through the current session: the composer collapses into a
    /// "jump to newest" pill until the transcript is back at the bottom.
    case backToLatest
}

/// The detached Liquid-Glass pill that lives BELOW the notch's bottom border. It
/// slides out from behind the body on open and retracts on tab-switch/close
/// (that motion is owned by `NotchView`). Real macOS 26 glass — no custom blur.
struct NotchTray: View {
    let mode: NotchTrayMode
    @Bindable var chat: ChatStore
    var onContinue: () -> Void = {}
    /// Jump the transcript back to the newest message (the "Latest" pill).
    var onBackToLatest: () -> Void = {}

    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var stopDimmed = false

    var body: some View {
        Group {
            switch mode {
            case .composer: composer
            case .stop: stopPill
            case .continueChat:
                actionPill(icon: "arrow.uturn.left", label: "Continue",
                           action: onContinue)
            case .backToLatest:
                // No Esc binding here — Esc should close the notch, not scroll.
                actionPill(icon: "arrow.down", label: "Latest", cancelShortcut: false,
                           action: onBackToLatest)
            case .hidden: EmptyView()
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Composer

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Menu {
                Button("Chat") { chat.selectedSkillName = nil }
                Divider()
                ForEach(chat.core.enabledSkills) { skill in
                    Button(skill.name) { chat.selectedSkillName = skill.name }
                }
                if chat.core.enabledSkills.isEmpty { Text("Enable or import skills in Settings") }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                    if let selected = chat.selectedSkillName { Text(selected).font(.rickCaption).lineLimit(1).frame(maxWidth: 100) }
                }
                .foregroundStyle(chat.selectedSkillName == nil ? Color.primary : Color.rickAccent)
                .frame(minWidth: 26, minHeight: 30)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .help(chat.selectedSkillName.map { "Selected skill: \($0)" } ?? "Choose a skill · Chat is the default")
            .accessibilityLabel("Choose a skill")
            TextField(
                "",
                text: $chat.input,
                prompt: Text("Ask anything…").foregroundStyle(.secondary),
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.rickBody)
            .foregroundStyle(.primary)
            .lineLimit(1...3) // grows to 3 lines, then the text scrolls inside
            .focused($inputFocused)
            // Return sends; Shift+Return inserts a newline (the field grows).
            // No .onSubmit — it would also fire on Shift+Return and send.
            .onKeyPress(.return) {
                if NSEvent.modifierFlags.contains(.shift) { return .ignored }
                send()
                return .handled
            }
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)

            Button { chat.chooseAttachments() } label: {
                Image(systemName: "paperclip")
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 30)
            }
            .buttonStyle(.plain)
            .help("Attach images or text files")
            .accessibilityLabel("Attach files")

            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(.primary.opacity(chat.canSend ? 1 : 0.25)))
            }
            .buttonStyle(.plain)
            .disabled(!chat.canSend)
            .accessibilityLabel("Send message")
        }
        .padding(.leading, 16)
        .padding(.trailing, 7)
        .padding(.vertical, 7)
        .trayGlass(cornerRadius: 22)
        .onAppear { inputFocused = true }
    }

    private func send() {
        chat.send()
        inputFocused = true
    }

    // MARK: - Stop

    private var stopPill: some View {
        Button { chat.interrupt() } label: {
            HStack(spacing: 6) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text("Stop")
                    .font(.rickCaption.weight(.medium))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .trayGlass()
            .opacity(stopDimmed ? 0.6 : 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .accessibilityLabel("Stop response")
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1).repeatForever(autoreverses: true)) {
                stopDimmed = true
            }
        }
    }

    // MARK: - Action pills (Back to latest / Continue)

    private func actionPill(icon: String, label: String, cancelShortcut: Bool = true,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(label)
                    .font(.rickCaption.weight(.medium))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .trayGlass()
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .keyboardShortcut(cancelShortcut ? .cancelAction : nil)
        .accessibilityLabel(label)
    }
}

private extension View {
    /// Let the native material supply the adaptive rim, lensing, and vibrancy.
    /// A fixed composer radius preserves comfortable text insets on multiple lines.
    func trayGlass(cornerRadius: CGFloat = 100) -> some View {
        glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }
}
