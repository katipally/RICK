import AppKit
import RChat
import MarkdownUI
import RStore
import SwiftUI

struct HomeView: View {
    @Bindable var chat: ChatStore
    /// Reports the height the transcript wants so the notch grows to fit it,
    /// capped by the view model. Only the current exchange determines its size;
    /// earlier exchanges remain above it in the scroll view.
    var onBodyHeightChange: (CGFloat) -> Void = { _ in }
    /// Bumped by the "Latest" pill to jump the transcript back to the newest row.
    var scrollToLatestTick: Int = 0
    /// Reports whether the user has scrolled up off the bottom, so the tray can
    /// swap the composer for the "Latest" pill.
    var onScrolledUpChange: (Bool) -> Void = { _ in }

    @State private var isDropTargeted = false
    @State private var currentTurnHeight: CGFloat = 0
    @State private var userIsScrolling = false
    @State private var isAtBottom = true
    @State private var position = ScrollPosition(edge: .top)
    @State private var viewportHeight: CGFloat = 0
    @State private var history: HistoryFeed?
    @State private var currentStartedAt: Date?
    @State private var keeper = PrependKeeper()
    @State private var accessoriesHeight: CGFloat = 0
    /// User browsing pauses automatic following, including during a response.
    @State private var scrolledUp = false

    /// Comfortable body height for the greeting (no conversation yet).
    private let greetingBaseHeight: CGFloat = 190

    private func reportBodyHeight() {
        let content = chat.messages.isEmpty ? greetingBaseHeight : max(100, currentTurnHeight)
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
        .animation(.snappy, value: isDropTargeted)
        // Keep parent tab/open animations out of transcript layout and offsets.
        .transaction { $0.animation = nil }
    }

    /// Older turns stay above a viewport-sized current exchange. The trailing
    /// space lets even a short question/answer align at the top without history
    /// sliding back into view when the response finishes. While the view sits at
    /// the bottom, growth keeps it there; scrolling up pauses that.
    private var transcript: some View {
        // The latest user message anchors the current turn; the answer grows below it.
        let messages = chat.messages
        let turnStart = messages.lastIndex(where: { $0.role == .user })
        let lastUserID = turnStart.map { messages[$0].id }
        let split = turnStart ?? 0
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                earlierConversations(hasMessages: !messages.isEmpty)
                if messages.isEmpty {
                    GreetingView()
                        .frame(height: max(0, viewportHeight - 14))
                        .frame(maxWidth: .infinity)
                } else {
                    if split > 0 {
                        VStack(alignment: .leading, spacing: 14) {
                            messageRows(messages[..<split])
                        }
                        .padding(.bottom, 14)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        messageRows(messages[split...])
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    // Measure the exchange BEFORE adding trailing space. History
                    // and the viewport filler must never drive panel height.
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        currentTurnHeight = height
                        reportBodyHeight()
                    }
                    .frame(maxWidth: .infinity,
                           minHeight: max(0, viewportHeight - 14), alignment: .topLeading)
                    .id("current-turn")
                }
            }
            .scrollTargetLayout()
            .padding(.top, 4)
            .padding(.bottom, 10)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.top, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.automatic)
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.2), .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: 10)
                Rectangle()
                LinearGradient(colors: [.black, .black.opacity(0.2)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 8)
            }
        }
        .onChange(of: lastUserID, initial: true) { _, _ in
            setBrowsing(false)
            onScrolledUpChange(false)
            reportBodyHeight()
            position.scrollTo(id: "current-turn", anchor: .top)
        }
        .onScrollPhaseChange { _, phase in
            let wasUserScrolling = userIsScrolling
            userIsScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
            if userIsScrolling {
                // Pause as soon as a gesture starts, before geometry changes.
                // A response arriving in that same frame must not steal it.
                setBrowsing(true)
            } else if phase == .idle && wasUserScrolling {
                setBrowsing(!isAtBottom)
            }
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { _, height in
            viewportHeight = height
        }
        .onScrollGeometryChange(for: Bool.self) { geo in
            let bottom = geo.contentOffset.y + geo.containerSize.height
            return bottom >= geo.contentSize.height - 20
        } action: { _, atBottom in
            isAtBottom = atBottom
            if userIsScrolling { setBrowsing(!atBottom) }
        }
        .pagesAbove(keeper, hasMore: history?.hasOlder ?? false) {
            history?.requestOlder(beforeInsert: keeper.willInsertAbove)
        }
        .task(id: chat.activeSegmentID) { await showEarlierConversations() }
        .onChange(of: scrollToLatestTick) { _, _ in
            setBrowsing(false)
            position.scrollTo(edge: .bottom)
        }
        .onChange(of: chat.core.approvals.current?.id) { _, id in
            guard id != nil else { return }
            setBrowsing(false)
            position.scrollTo(edge: .bottom)
        }
        // A request that arrived while another tab was showing, or that the tray pill asked for.
        .task {
            guard chat.core.approvals.current != nil else { return }
            await Task.yield()
            setBrowsing(false)
            position.scrollTo(edge: .bottom)
        }
    }

    /// Conversations before the live one, read-only context above it. Rows are laid out lazily and arrive a page at a time
    /// as the top nears; the keeper holds the rows on screen still while a page lands above them.
    private func earlierConversations(hasMessages: Bool) -> some View {
        let items = history?.items ?? []
        return VStack(alignment: .leading, spacing: 0) {
            HistoryRows(items: items)
            if !items.isEmpty, hasMessages, let currentStartedAt {
                SegmentDivider(date: currentStartedAt).padding(.top, 14)
            }
        }
        .padding(.bottom, items.isEmpty ? 0 : 14)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if let y = keeper.rowsResized(to: height) { position.scrollTo(y: y) }
        }
    }

    private func showEarlierConversations() async {
        let feed = history ?? HistoryFeed(sessions: chat.sessions)
        history = feed
        let current = chat.activeSegmentID
        if let current { currentStartedAt = await chat.sessions.startedAt(ofSegment: current) } else { currentStartedAt = nil }
        await feed.reset(.earlier(than: current), beforeInsert: keeper.willInsertAbove)
    }

    @ViewBuilder
    private func messageRows(_ messages: ArraySlice<DisplayMessage>) -> some View {
        let latestID = chat.latestAssistant?.id
        ForEach(messages) { message in
            MessageRow(message: message,
                       onRetry: (message.role == .assistant && chat.canRetry
                                 && message.id == latestID)
                           ? { chat.retryLast() } : nil,
                       approvals: message.id == latestID ? chat.core.approvals : nil,
                       approvalDetailHeight: max(72, viewportHeight * 0.4))
                .fixedSize(horizontal: false, vertical: true)
                .id(message.id)
        }
    }

    private func setBrowsing(_ browsing: Bool) {
        guard scrolledUp != browsing else { return }
        scrolledUp = browsing
        onScrolledUpChange(browsing)
    }

    /// Transient composing accessories shown at the bottom of the body: pending
    /// attachments + the single error surface. The composer itself is the
    /// floating glass tray below the notch; these ride the answer so drag-drop
    /// and errors stay visually attached to the conversation.
    @ViewBuilder
    private var accessories: some View {
        let banner = chat.core.modelBanner
        let hasContent = chat.errorText != nil || chat.contextNotice != nil || banner != nil || !chat.attachments.isEmpty
        VStack(spacing: 8) {
            if let banner {
                modelBanner(banner.text, action: banner.action)
            }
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

    private func modelBanner(_ text: String, action: RickCore.BannerAction?) -> some View {
        HStack(spacing: 8) {
            Label(text, systemImage: "arrow.down.circle")
                .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let action {
                Button(action.title) { chat.core.perform(action) }
                    .buttonStyle(.plain)
                    .font(.rickCaption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            Button { chat.core.dismissBanner() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss model notice")
        }
    }

    /// The single error surface: message + dismiss, and Retry when the newest reply failed, above the composer.
    private func errorBanner(_ error: String) -> some View {
        HStack(spacing: 8) {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.hierarchical)
                .font(.rickCaption)
                .foregroundStyle(Color.rickError)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if chat.canRetry && chat.newestReplyFailed {
                Button("Retry") { chat.retryLast() }
                    .buttonStyle(.plain)
                    .font(.rickCaption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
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
    /// Set on the live row only: the queue whose first request waits at the end of the reply.
    var approvals: InlineApprovalPresenter? = nil
    var approvalDetailHeight: CGFloat = 120

    /// Reasoning timing, measured live from this row's stream (nil for restored
    /// history, where the elapsed time can't be reconstructed).
    @State private var thinkingStartedAt: Date?
    @State private var thinkingDuration: TimeInterval?

    private func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.text, forType: .string)
    }

    /// Streaming with nothing on screen, or only finished steps, means the model is still working.
    private var showsThinkingDots: Bool {
        guard message.isStreaming else { return false }
        guard case .tool(let step) = message.reply.parts.last else { return message.reply.parts.isEmpty }
        return step.status != .running
    }

    @ViewBuilder private var approvalCard: some View {
        if message.isStreaming, let approvals, let pending = approvals.current {
            ApprovalCard(request: pending.request, total: approvals.queue.count, isArmed: approvals.isArmed,
                         detailHeight: approvalDetailHeight) { decision in
                withAnimation(.snappy(duration: 0.2)) { approvals.decide(decision, for: pending.id) }
            }
            .id(pending.id)
            .onAppear { approvals.cardAppeared(pending.id) }
            .transition(.opacity)
        }
    }

    @ViewBuilder private var footer: some View {
        switch message.reply.end {
        case .stopped: ReplyNote("Stopped", symbol: "stop.circle")
        case .interrupted: ReplyNote("Interrupted before the reply finished", symbol: "exclamationmark.circle")
        case .cutOff: ReplyNote("Reply cut off at the length limit. Ask Rick to continue or raise the reply budget in Settings.", symbol: "scissors")
        case .failed(let error): ReplyNote(error, symbol: "exclamationmark.triangle.fill", isError: true, onRetry: onRetry)
        case .complete, nil: EmptyView()
        }
    }

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 4) {
                    if !message.images.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(Array(message.images.enumerated()), id: \.offset) { index, image in
                                ImageThumbnail(image: image, cacheKey: "\(message.id)#\(index)", size: 44)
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
                    ThinkingDisclosure(text: message.thinking, duration: thinkingDuration, isStreaming: message.isStreaming && message.text.isEmpty)
                }
                // Parts only ever append, so position is a stable identity: a text
                // segment keeps its Markdown view from the first token to restore.
                ForEach(Array(message.reply.parts.enumerated()), id: \.offset) { _, part in
                    switch part {
                    case .text(let text):
                        Markdown(text)
                            .markdownTheme(.rick)
                            .textSelection(.enabled)
                            .contextMenu {
                                Button("Copy", action: copyText)
                                if let onRetry {
                                    Button("Try again", action: onRetry)
                                }
                            }
                    case .tool(let step):
                        ToolStepRow(step: step)
                    }
                }
                approvalCard
                if showsThinkingDots { ThinkingDots() }
                footer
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

/// Decoded thumbnails, so scrolling and streaming never decode an image in `body`.
@MainActor private enum ThumbnailCache {
    static let images = NSCache<NSString, NSImage>()

    static func cached(_ key: String) -> NSImage? { images.object(forKey: key as NSString) }

    /// Reads and downsamples off the main thread; the result is cached by `key`.
    static func thumbnail(_ source: ImageSource, key: String, pixels: CGFloat, store: AttachmentStore?) async -> NSImage? {
        if let hit = cached(key) { return hit }
        guard let decoded = await Task.detached(priority: .utility, operation: { decode(source, pixels: pixels, store: store) }).value else { return nil }
        let image = NSImage(cgImage: decoded, size: .zero)
        images.setObject(image, forKey: key as NSString)
        return image
    }

    nonisolated private static func decode(_ source: ImageSource, pixels: CGFloat, store: AttachmentStore?) -> CGImage? {
        let origin: CGImageSource?
        if let url = store?.url(for: source) { origin = CGImageSourceCreateWithURL(url as CFURL, nil) }
        else if source.file == nil, let data = Data(base64Encoded: source.base64Data) { origin = CGImageSourceCreateWithData(data as CFData, nil) }
        else { origin = nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: pixels]
        return origin.flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
    }
}

/// Renders an ImageSource, inline or stored, as a small rounded thumbnail.
private struct ImageThumbnail: View {
    let image: ImageSource
    /// Identifies an inline image in the decode cache, e.g. its message id and position. Stored images are keyed by file.
    let cacheKey: String
    var size: CGFloat = 28
    @Environment(\.attachmentStore) private var store
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: NSImage?

    private var key: String { "\(image.file ?? cacheKey)@\(Int(size * displayScale))" }

    var body: some View {
        Group {
            if let thumbnail = loaded ?? ThumbnailCache.cached(key) {
                Image(nsImage: thumbnail)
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
        .task(id: key) { loaded = await ThumbnailCache.thumbnail(image, key: key, pixels: size * displayScale, store: store) }
    }
}

/// One tool or desktop step: a compact row that expands to its full argument and result.
private struct ToolStepRow: View {
    let step: ToolStep
    @State private var expanded = false

    private var symbol: String {
        switch step.status {
        case .running: ""
        case .done: "checkmark.circle"
        case .failed: "xmark.circle"
        case .denied: "hand.raised"
        }
    }

    private var tint: Color {
        switch step.status {
        case .running: .rickTextSecondary
        case .done: .rickSuccess
        case .failed: .rickError
        case .denied: .rickWarning
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    if step.status == .running {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: symbol).foregroundStyle(tint)
                    }
                    Text(step.name).font(.rickCaption.weight(.medium)).lineLimit(1)
                    Text(step.argument)
                        .foregroundStyle(Color.rickTextTertiary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let duration = step.duration {
                        Text(Duration.seconds(duration), format: .units(allowed: [.minutes, .seconds], width: .narrow, fractionalPart: .show(length: 1)))
                            .font(.rickFootnote).monospacedDigit()
                            .foregroundStyle(Color.rickTextTertiary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.rickFootnote.weight(.semibold))
                        .foregroundStyle(Color.rickTextTertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .accessibilityLabel("\(step.name) \(step.argument)")
            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    if !step.argument.isEmpty { Text(step.argument) }
                    if !step.result.isEmpty { Text(step.result).foregroundStyle(tint == .rickTextSecondary ? Color.rickTextSecondary : tint) }
                }
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Compact line under a reply that ended early or badly, identical live and restored.
private struct ReplyNote: View {
    let text: String
    let symbol: String
    var isError = false
    var onRetry: (() -> Void)?

    init(_ text: String, symbol: String, isError: Bool = false, onRetry: (() -> Void)? = nil) {
        self.text = text; self.symbol = symbol; self.isError = isError; self.onRetry = onRetry
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label(text, systemImage: symbol)
                .symbolRenderingMode(.hierarchical)
                .font(.rickFootnote)
                .foregroundStyle(isError ? Color.rickError : Color.rickTextTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onRetry {
                Button("Retry", action: onRetry)
                    .buttonStyle(.plain)
                    .font(.rickFootnote.weight(.semibold))
                    .foregroundStyle(Color.rickTextSecondary)
            }
        }
        .padding(.top, 2)
    }
}

private struct AttachmentChip: View {
    let attachment: Attachment
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            if let image = attachment.image {
                ImageThumbnail(image: image, cacheKey: attachment.id, size: 22)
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

/// Collapsed reasoning shown above an answer. It streams live while open and is saved with the reply.
private struct ThinkingDisclosure: View {
    let text: String
    var duration: TimeInterval?
    var isStreaming = false

    @State private var expanded = false

    private var title: String {
        if isStreaming { return "Thinking…" }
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
            .defaultScrollAnchor(isStreaming ? .bottom : .top, for: .sizeChanges)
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
