import SwiftUI

/// What the floating glass tray below the notch is showing. One slot, four
/// contents: the Home composer, the "Back to latest" affordance while browsing
/// history, the Stop control while the agent works, the approval wait that
/// replaces it while a card needs an answer, and "Continue" for an open History
/// conversation.
enum NotchTrayMode: Equatable {
    case hidden
    case composer
    case stop
    /// A request is waiting on the user. Stop still works and counts as deny.
    case awaitingApproval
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
            case .awaitingApproval: approvalPill
            case .continueChat:
                actionPill(icon: "arrow.uturn.left", label: "Continue",
                           action: onContinue)
            case .backToLatest: latestPill
            case .hidden: EmptyView()
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Composer

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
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

    // MARK: - Awaiting approval

    private var approvalPill: some View {
        HStack(spacing: 2) {
            Button(action: onBackToLatest) {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.rickWarning)
                    Text("Waiting for your approval")
                        .font(.rickCaption.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.primary)
                .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .accessibilityLabel("Waiting for your approval")
            .accessibilityHint("Scrolls to the request")
            stopSegment(help: "Stop and deny")
        }
        .trayGlass()
    }

    private func stopSegment(help: String) -> some View {
        Button { chat.interrupt() } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.leading, 8).padding(.trailing, 14).padding(.vertical, 8)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .help(help)
        .accessibilityLabel(help)
    }

    // MARK: - Action pills (Back to latest / Continue)

    /// Scrolling up during a response must not hide Stop.
    @ViewBuilder private var latestPill: some View {
        if chat.phase == .responding {
            HStack(spacing: 2) {
                Button(action: onBackToLatest) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Latest")
                            .font(.rickCaption.weight(.medium))
                    }
                    .foregroundStyle(.primary)
                    .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .accessibilityLabel("Latest")
                stopSegment(help: "Stop")
            }
            .trayGlass()
        } else {
            actionPill(icon: "arrow.down", label: "Latest", cancelShortcut: false, action: onBackToLatest)
        }
    }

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
        background(RoundedRectangle(cornerRadius: cornerRadius).hitSurface())
            .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }
}
