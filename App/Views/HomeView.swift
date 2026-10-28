import AppKit
import RChat
import MarkdownUI
import SwiftUI

struct HomeView: View {
    @Bindable var chat: ChatStore
    /// Reports the height the transcript wants so the notch grows to fit it,
    /// capped by the view model. Home is a plain chat: the full session history,
    /// newest at the bottom, auto-growing to fit then scrolling.
    var onBodyHeightChange: (CGFloat) -> Void = { _ in }
    /// Starts a fresh conversation (the compose button / ⌘N).
    var onNewSession: () -> Void = {}
    /// Bumped by the "Latest" pill to jump the transcript back to the newest row.
    var scrollToLatestTick: Int = 0
    /// Reports whether the user has scrolled up off the bottom, so the tray can
    /// swap the composer for the "Latest" pill.
    var onScrolledUpChange: (Bool) -> Void = { _ in }

    @State private var isDropTargeted = false
    @State private var contentHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    @State private var accessoriesHeight: CGFloat = 0
    /// True once the user has scrolled up off the bottom. Freezes the
    /// auto-follow so browsing history isn't yanked back down when the
    /// LazyVStack re-measures its height as rows lazily instantiate.
    @State private var scrolledUp = false

    /// Comfortable body height for the greeting (no conversation yet).
    private let greetingBaseHeight: CGFloat = 190

    /// A transcript row that repeats the composer error banner verbatim is
    /// suppressed so the failure renders on a single surface.
    private var visibleMessages: [DisplayMessage] {
        chat.messages.filter { !($0.isError && $0.text == chat.errorText) }
    }

    /// The latest user message — the anchor for the current turn. Streaming keeps
    /// this pinned to the top so the answer grows DOWNWARD (only the bottom edge
    /// moves) instead of scrolling the whole transcript up.
    private var lastUserID: String? {
        visibleMessages.last(where: { $0.role == .user })?.id
    }

    private func reportBodyHeight() {
        let content = visibleMessages.isEmpty ? greetingBaseHeight : contentHeight
        onBodyHeightChange(content + accessoriesHeight + 16)
    }

    var body: some View {
        VStack(spacing: 0) {
            transcript
            // Transient composing accessories (pending attachments + the single
            // error surface). The composer itself is the floating glass tray
            // below the notch; these stay in the body so they ride the answer.
            accessories
        }
        .dropDestination(for: URL.self) { urls, _ in
            for url in urls {
                if let attachment = AttachmentLoader.load(url: url) {
                    chat.addAttachment(attachment)
                }
            }
            return true
        } isTargeted: { isDropTargeted = $0 }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.white.opacity(0.4), style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .padding(6)
                    .overlay(Text("Drop to attach").font(.rickRow).foregroundStyle(.white.opacity(0.6)))
                    .transition(.opacity)
            }
        }
        // Compose a fresh conversation. Hidden on the empty greeting (already new).
        .overlay(alignment: .topTrailing) {
            if !visibleMessages.isEmpty {
                Button(action: onNewSession) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.rickSurface))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .keyboardShortcut("n", modifiers: .command)
                .help("New conversation (⌘N)")
                .accessibilityLabel("New conversation")
                .transition(.opacity)
            }
        }
        .animation(.snappy, value: isDropTargeted)
        .animation(.snappy, value: visibleMessages.isEmpty)
    }

    /// The full conversation, newest at the bottom. The notch auto-grows to fit
    /// the transcript (capped by the view model); longer histories scroll.
    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if visibleMessages.isEmpty {
                        GreetingView()
                            .containerRelativeFrame(.vertical) { height, _ in height * 0.96 }
                            .frame(maxWidth: .infinity)
                    } else {
                        ForEach(visibleMessages) { message in
                            MessageRow(
                                message: message,
                                onRetry: (message.role == .assistant && chat.canRetry
                                          && message.id == chat.latestAssistant?.id)
                                    ? { chat.retryLast() } : nil
                            )
                            .id(message.id)
                        }
                        Color.clear.frame(height: 1).id("bottom-anchor")
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 10)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    contentHeight = height
                    reportBodyHeight()
                }
            }
            // Top-anchored: as the answer grows, the offset from the top holds, so
            // content stays put and only the bottom extends (the notch grows to
            // fit) — no whole-transcript scroll-up while streaming.
            .defaultScrollAnchor(.top)
            .scrollIndicators(.hidden)
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(0.2), .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 10)
                    Rectangle()
                    // While streaming, a taller fade at the bottom so each new
                    // line materializes (fades in) as it appears, then solidifies.
                    LinearGradient(colors: [.black, .black.opacity(chat.phase == .responding ? 0.0 : 0.2)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: chat.phase == .responding ? 32 : 8)
                }
                .animation(.smooth(duration: 0.35), value: chat.phase)
            }
            // Frame the current turn ONCE when it starts — pin the question to the
            // top so the answer grows beneath it. Nothing scrolls mid-stream, so
            // existing text never shifts (only new lines append below).
            .onChange(of: chat.phase) { _, phase in
                if phase == .responding {
                    withAnimation(.smooth(duration: 0.35)) { scrollToTurn(proxy) }
                }
            }
            // A message arriving while idle (e.g. a proactive nudge) reveals itself.
            .onChange(of: chat.messages.count) { _, _ in
                guard chat.phase != .responding else { return }
                withAnimation(.smooth(duration: 0.35)) { scrollToTurn(proxy) }
            }
            // Track the visible height so we know when the answer overflows.
            .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { _, h in
                viewportHeight = h
            }
            // Scrolled up = content overflows AND we're not pinned near the
            // bottom. Drives the composer↔"Latest" pill swap.
            .onScrollGeometryChange(for: Bool.self) { geo in
                let maxOffset = geo.contentSize.height - geo.containerSize.height
                return maxOffset > 8 && geo.contentOffset.y < maxOffset - 24
            } action: { _, up in
                scrolledUp = up
                onScrolledUpChange(up)
            }
            // The "Latest" pill jumps back to the newest row; the resulting
            // geometry change flips scrolled-up off and restores the composer.
            .onChange(of: scrollToLatestTick) { _, _ in
                scrolledUp = false
                onScrolledUpChange(false)
                withAnimation(.smooth(duration: 0.3)) { proxy.scrollTo("bottom-anchor", anchor: .bottom) }
            }
            // Once the transcript overflows the panel (max height reached), follow
            // the bottom on content growth so the latest interaction stays visible
            // — streaming tokens, the plain→Markdown reflow when a turn settles,
            // and a new prompt/answer appended while already at max height. But
            // NOT while the user has scrolled up to read history: their position
            // is held (a LazyVStack height re-measure must not snap them down).
            // While streaming we always follow — the answer is the newest thing.
            .onChange(of: contentHeight) { _, _ in
                guard contentHeight > viewportHeight + 4 else { return }
                guard chat.phase == .responding || !scrolledUp else { return }
                proxy.scrollTo("bottom-anchor", anchor: .bottom)
            }
            .onAppear {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(50))
                    scrollToTurn(proxy)
                }
            }
        }
    }

    private func scrollToTurn(_ proxy: ScrollViewProxy) {
        if let id = lastUserID {
            proxy.scrollTo(id, anchor: .top)
        } else {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
        }
    }

    /// Transient composing accessories shown at the bottom of the body: pending
    /// attachments + the single error surface. The composer itself is the
    /// floating glass tray below the notch; these ride the answer so drag-drop
    /// and errors stay visually attached to the conversation.
    @ViewBuilder
    private var accessories: some View {
        let hasContent = chat.errorText != nil || chat.contextNotice != nil || !chat.attachments.isEmpty
        VStack(spacing: 8) {
            if let notice = chat.contextNotice {
                Label(notice, systemImage: "info.circle")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = chat.errorText {
                errorBanner(error)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            if !chat.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(chat.attachments) { attachment in
                            AttachmentChip(attachment: attachment) { chat.removeAttachment(attachment.id) }
                                .transition(.opacity.combined(with: .scale(scale: 0.9)))
                        }
                    }
                }
            }
        }
        .padding(.top, hasContent ? 8 : 0)
        .animation(.snappy, value: chat.errorText)
        .animation(.snappy, value: chat.attachments)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            accessoriesHeight = height
            reportBodyHeight()
        }
    }

    /// The single error surface: message + Retry + dismiss, above the composer.
    private func errorBanner(_ error: String) -> some View {
        HStack(spacing: 8) {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.hierarchical)
                .font(.rickCaption)
                .foregroundStyle(Color.rickError)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Retry") { chat.retryLast() }
                .buttonStyle(.plain)
                .font(.rickCaption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
            Button { chat.errorText = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.rickError.opacity(0.12)))
    }
}

/// LocalNotch-style idle state: a personal greeting with the live date/time.
private struct GreetingView: View {
    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: .now)
        let salute = switch hour {
        case 0..<5: "Good night"
        case 5..<12: "Good morning"
        case 12..<17: "Good afternoon"
        default: "Good evening"
        }
        let name = NSFullUserName().components(separatedBy: " ").first ?? ""
        return name.isEmpty ? "\(salute)." : "\(salute), \(name)."
    }

    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            Text(greeting)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(.white)
            TimelineView(.everyMinute) { context in
                Text(context.date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().hour().minute()))
                    .font(.rickRow)
                    .monospacedDigit()
                    .foregroundStyle(Color.rickTextSecondary)
            }
            Text("Ask anything, or drop a file to attach")
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextTertiary)
                .padding(.top, 2)
            Spacer()
        }
        .multilineTextAlignment(.center)
    }
}

struct MessageRow: View {
    let message: DisplayMessage
    /// "Try again" — re-sends the exchange; only set on Home's last assistant row.
    var onRetry: (() -> Void)? = nil

    /// Reasoning timing, measured live from this row's stream (nil for restored
    /// history, where the elapsed time can't be reconstructed).
    @State private var thinkingStartedAt: Date?
    @State private var thinkingDuration: TimeInterval?

    private func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.text, forType: .string)
    }

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 4) {
                    if !message.images.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(Array(message.images.enumerated()), id: \.offset) { _, image in
                                ImageThumbnail(image: image, size: 44)
                            }
                        }
                    }
                    if !message.text.isEmpty {
                        Text(message.text)
                            .font(.rickBody)
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color.rickSurfaceActive)
                                    .strokeBorder(Color.rickStroke, lineWidth: 1)
                            )
                            .contextMenu {
                                Button("Copy", action: copyText)
                            }
                    }
                }
            }
        default:
            VStack(alignment: .leading, spacing: 6) {
                if !message.thinking.isEmpty {
                    ThinkingDisclosure(text: message.thinking, duration: thinkingDuration)
                }
                if message.isError {
                    Label(message.text, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.rickError)
                } else if message.isStreaming {
                    // Lightweight plain text while streaming (no per-token Markdown
                    // re-parse/reflow); swaps to full Markdown once the answer
                    // settles below.
                    if message.text.isEmpty {
                        ThinkingDots()
                    } else {
                        Text(message.text)
                            .font(.rickBody)
                            .foregroundStyle(Color.rickTextPrimary)
                            .textSelection(.enabled)
                    }
                } else if !message.text.isEmpty {
                    Markdown(message.text)
                        .markdownTheme(.rick)
                        .textSelection(.enabled)
                        .contextMenu {
                            Button("Copy", action: copyText)
                            if let onRetry {
                                Button("Try again", action: onRetry)
                            }
                        }
                }
                if message.isStopped {
                    Label("Stopped", systemImage: "stop.circle")
                        .font(.rickFootnote)
                        .foregroundStyle(.white.opacity(0.4))
                        .padding(.top, 2)
                }

            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onAppear {
                if !message.thinking.isEmpty, thinkingStartedAt == nil { thinkingStartedAt = Date() }
            }
            .onChange(of: message.thinking.isEmpty) { _, isEmpty in
                if !isEmpty, thinkingStartedAt == nil { thinkingStartedAt = Date() }
            }
            .onChange(of: message.text.isEmpty) { _, textEmpty in
                if !textEmpty, thinkingDuration == nil, let start = thinkingStartedAt {
                    thinkingDuration = Date.now.timeIntervalSince(start)
                }
            }
        }
    }
}

/// Renders an ImageSource (base64) as a small rounded thumbnail.
private struct ImageThumbnail: View {
    let image: ImageSource
    var size: CGFloat = 28

    var body: some View {
        if let data = Data(base64Encoded: image.base64Data), let nsImage = NSImage(data: data) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            Image(systemName: "photo")
                .font(.rickFootnote)
                .foregroundStyle(.white.opacity(0.55))
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.white.opacity(0.08)))
        }
    }
}

private struct AttachmentChip: View {
    let attachment: Attachment
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            if let image = attachment.image {
                ImageThumbnail(image: image, size: 22)
            } else {
                Image(systemName: "doc.text")
                    .font(.rickFootnote)
            }
            Text(attachment.filename)
                .font(.rickCaption)
                .lineLimit(1)
                .frame(maxWidth: 120)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(attachment.filename)")
        }
        .foregroundStyle(.white.opacity(0.7))
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .padding(.vertical, 4)
        .background(Capsule().fill(.white.opacity(0.1)))
    }
}

/// Collapsed reasoning shown above an answer. `DisplayMessage.thinking` is
/// captured while streaming but was never surfaced; this reveals it on demand.
private struct ThinkingDisclosure: View {
    let text: String
    var duration: TimeInterval?

    @State private var expanded = false

    private var title: String {
        if let duration, duration >= 0.5 {
            return "Thought for \(Int(duration.rounded()))s"
        }
        return "Thought process"
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ScrollView {
                Text(text)
                    .font(.rickCaption)
                    .foregroundStyle(.white.opacity(0.5))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            .padding(.top, 4)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "brain")
                    .font(.system(size: 9))
                Text(title)
                    .font(.rickCaption.weight(.medium))
            }
            .foregroundStyle(.white.opacity(0.5))
        }
        .disclosureGroupStyle(ThinkingDisclosureStyle())
    }
}

/// A rotating chevron instead of the platform disclosure triangle, matching the
/// notch's tool rows.
private struct ThinkingDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { configuration.isExpanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    configuration.label
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.4))
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)

            if configuration.isExpanded {
                configuration.content
                    .transition(.opacity)
            }
        }
    }
}

private struct ThinkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = 0.0

    var body: some View {
        Group {
            if reduceMotion {
                Text("…")
                    .font(.rickBody)
                    .foregroundStyle(.white.opacity(0.55))
            } else {
                HStack(spacing: 4) {
                    ForEach(0..<3) { i in
                        Circle()
                            .fill(.white.opacity(0.5))
                            .frame(width: 5, height: 5)
                            .scaleEffect(1 + 0.4 * sin(phase + Double(i) * 0.6))
                    }
                }
                .onAppear {
                    withAnimation(.linear(duration: 1.0).repeatForever(autoreverses: false)) { phase = .pi * 2 }
                }
            }
        }
        .accessibilityHidden(true)
    }
}
