import PhotosUI
import RChat
import RCore
import RDesign
import RPhone
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Rick's message bar: a plus for photos, camera and files, a glass field that grows with the text, and one button that dictates, sends and, while a turn runs, stops it or queues what is typed.
/// A leading `/` lists commands and a trailing `@` lists what can be mentioned.
/// It sits in the chat's bottom safe area, so the keyboard lifts it and the transcript scrolls behind its glass.
struct RickComposer: View {
    let thread: ThreadModel
    let focused: FocusState<Bool>.Binding
    /// The message being answered, shown above the field and sent with the next message.
    let reply: ReplyQuote?
    let clearReply: () -> Void
    let onSend: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var scaledSide = RickSize.hitTarget
    @State private var text: String
    @State private var attachments: [ComposerAttachment] = []
    @State private var importing = 0
    @State private var notice: String?
    @State private var showsPhotos = false
    @State private var showsCamera = false
    @State private var showsFiles = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var dictation = Dictation()
    @State private var flight: SendFlight?
    @State private var mentions: [Mention] = []
    @State private var highlighted = 0
    /// The text the person dismissed the suggestions for, so they come back when the text changes.
    @State private var dismissedFor: String?
    @State private var queues = 0
    @State private var taps = 0
    @State private var stops = 0
    /// The stored message the field's words replace when sent.
    @State private var editing: String?

    private static let maxAttachments = 10
    /// Where the buttons beside the field stop growing with text size: the plus button's size at xxxLarge. Past it the field would lose its width to them.
    fileprivate static let maxButtonScale: CGFloat = 1.35
    private static var limitNotice: String { String(localized: "You can attach up to \(maxAttachments) items.") }
    /// A camera picture is kept at this many pixels on its longer side: more than a model reads, and a fraction of what the sensor makes.
    private nonisolated static let cameraLongEdge: CGFloat = 2048
    private nonisolated static let cameraQuality: CGFloat = 0.8

    init(thread: ThreadModel, focused: FocusState<Bool>.Binding, reply: ReplyQuote?, clearReply: @escaping () -> Void, onSend: @escaping () -> Void) {
        self.thread = thread
        self.focused = focused
        self.reply = reply
        self.clearReply = clearReply
        self.onSend = onSend
        _text = State(initialValue: thread.draft)
    }

    private var side: CGFloat { min(scaledSide, RickSize.hitTarget * Self.maxButtonScale) }

    /// A tall field keeps the transcript in view: fewer lines in landscape and at accessibility sizes, where each line is large.
    private var maxLines: Int { verticalSizeClass == .compact ? 3 : typeSize.isAccessibilitySize ? 4 : 6 }
    private var canSend: Bool { importing == 0 && (!attachments.isEmpty || text.contains { !$0.isWhitespace }) }
    private var canQueue: Bool { text.contains { !$0.isWhitespace } }
    private var showsChips: Bool { !attachments.isEmpty || importing > 0 }

    private func slot(running: Bool) -> SendStopButton.Slot {
        if running { canQueue ? .queue : .stop } else if canSend || !Dictation.isSupported { .send } else { .dictate(listening: dictation.isListening) }
    }

    /// Fewer rows where height is short: landscape and accessibility sizes.
    private var suggestionRows: Int { verticalSizeClass == .compact || typeSize.isAccessibilitySize ? 3 : 5 }

    private var suggestions: [ComposerSuggestion] {
        guard dismissedFor != text, let trigger = ComposerTrigger(text: text) else { return [] }
        let rows = switch trigger {
        case .command(let query): ComposerSuggestion.commands(matching: query, replying: reply != nil, canViewScreen: app.viewer.unreachable == nil)
        case .mention(_, let query): ComposerSuggestion.mentions(matching: query)
        }
        return Array(rows.prefix(suggestionRows))
    }

    var body: some View {
        let running = thread.status.isRunning
        let rows = suggestions
        let queued = thread.queuedHere
        let alert = notice ?? dictation.failure
        VStack(spacing: RickSpacing.sm) {
            if !rows.isEmpty {
                SuggestionList(rows: rows, highlighted: min(highlighted, rows.count - 1), pick: accept)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: RickMotion.pressScale, anchor: .bottom)))
            }
            if let message = alert {
                ComposerNotice(message: message, opensSettings: notice == nil && dictation.needsSettings, dismiss: dismissNotice)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: RickMotion.pressScale, anchor: .bottomLeading)))
            }
            if let browser = app.browser, browser.isOpen {
                BrowsingChip(needsYou: browser.needsYou) { app.showBrowser() }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: RickMotion.pressScale, anchor: .bottomLeading)))
            }
            if !queued.isEmpty {
                QueuedChips(items: queued, edit: unqueue, remove: { _ = thread.unqueue($0.id) })
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: RickMotion.pressScale, anchor: .bottomTrailing)))
            }
            if editing != nil {
                EditingChip(cancel: cancelEdit)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: RickMotion.pressScale, anchor: .bottomLeading)))
            }
            if let reply {
                ReplyChip(quote: reply, cancel: clearReply)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: RickMotion.pressScale, anchor: .bottomLeading)))
            }
            if showsChips {
                AttachmentChips(attachments: attachments, importing: importing, remove: remove)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: RickMotion.pressScale, anchor: .bottomLeading)))
            }
            RickGlassGroup(spacing: RickSpacing.xxs) {
                HStack(alignment: .bottom, spacing: RickSpacing.xs) {
                    attachMenu
                    field(running: running)
                }
            }
        }
        .rickAnimation(.morph, value: showsChips)
        .rickAnimation(.morph, value: alert)
        .rickAnimation(.morph, value: reply?.id)
        .rickAnimation(.morph, value: editing)
        .rickAnimation(.morph, value: rows.map(\.id))
        .rickAnimation(.morph, value: queued.map(\.id))
        .rickAnimation(.morph, value: app.browser?.isOpen)
        .sensoryFeedback(RickHaptic.snap, trigger: queues)
        .sensoryFeedback(RickHaptic.snap, trigger: taps)
        .sensoryFeedback(RickHaptic.medium, trigger: stops)
        .frame(maxWidth: ChatTheme.readableWidth)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, RickSpacing.lg)
        .padding(.bottom, RickSpacing.xs)
        .onChange(of: text) { _, new in
            thread.draft = new
            highlighted = 0
            mentions.removeAll { !new.contains(MentionedText.token($0)) }
        }
        .onChange(of: thread.segmentID) {
            dictation.cancel()
            discardAttachments()
            text = thread.draft
            mentions = []
            editing = nil
        }
        .onChange(of: thread.editRequest) { _, request in
            guard let request else { return }
            thread.editRequest = nil
            dictation.cancel()
            discardAttachments()
            text = request.text
            mentions = request.mentions
            attachments = request.staged
            editing = request.replacing
            focused.wrappedValue = true
        }
        .onChange(of: thread.returned) { _, words in
            guard let words else { return }
            thread.returned = nil
            text = text.isEmpty ? words : words + "\n\n" + text
        }
        .onChange(of: focused.wrappedValue) { _, editing in if editing { dictation.cancel() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { dictation.cancel() } }
        .onChange(of: app.cameraRequests) { if CameraCapture.isAvailable { showsCamera = true } }
        .onChange(of: app.photoRequests) { showsPhotos = true }
        .onChange(of: app.composerRequests) { focused.wrappedValue = true }
        .onDisappear { dictation.cancel() }
        .photosPicker(isPresented: $showsPhotos, selection: $photos, maxSelectionCount: max(Self.maxAttachments - attachments.count, 1), matching: .images)
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            add(count: items.count) { await Self.stage(items) }
        }
        .fullScreenCover(isPresented: $showsCamera) {
            CameraCapture { image in
                showsCamera = false
                if let image { add(count: 1) { [await Self.stage(image)] } }
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            add(count: urls.count) { await Self.stage(urls) }
        }
    }

    // MARK: pieces

    private var attachMenu: some View {
        Menu {
            if attachments.count >= Self.maxAttachments {
                Text(Self.limitNotice)
            } else {
                Button { showsPhotos = true } label: { Label("Photos", systemImage: "photo.on.rectangle") }
                    .accessibilityIdentifier("composerAttachPhotos")
                if CameraCapture.isAvailable {
                    Button { showsCamera = true } label: { Label("Camera", systemImage: "camera") }
                        .accessibilityIdentifier("composerAttachCamera")
                }
                Button { showsFiles = true } label: { Label("Files", systemImage: "folder") }
                    .accessibilityIdentifier("composerAttachFiles")
            }
        } label: {
            RickGlassIcon(systemName: "plus", label: "Attach")
        }
        .accessibilityIdentifier("composerAttach")
    }

    private func field(running: Bool) -> some View {
        let prompt: LocalizedStringKey = dictation.isListening ? "Listening…" : typeSize.isAccessibilitySize ? "Message" : "Message Rick"
        return HStack(alignment: .bottom, spacing: RickSpacing.xs) {
            TextField(prompt, text: $text, axis: .vertical)
                .font(.rickBody)
                .foregroundStyle(Color.rickTextPrimary)
                .lineLimit(1...maxLines)
                .focused(focused)
                .padding(.leading, RickSpacing.md)
                .padding(.vertical, RickSpacing.xs)
                .frame(minHeight: side - 2 * RickSpacing.xxs)
                .pasteDestination(for: PickedPhoto.self) { land($0.map { .success($0.attachment) }) }
                .onKeyPress(.downArrow) { step(1) }
                .onKeyPress(.upArrow) { step(-1) }
                .onKeyPress(.tab) { acceptHighlighted(needsQuery: false) }
                .onKeyPress(.return) { acceptHighlighted(needsQuery: true) }
                .onKeyPress(.escape) {
                    guard !suggestions.isEmpty else { return .ignored }
                    dismissedFor = text
                    return .handled
                }
                .accessibilityIdentifier("composerField")
            SendStopButton(slot: slot(running: running), dictation: dictation, enabled: canSend, send: send, queue: queue, stop: stop, dictate: toggleDictation, voice: openVoice)
        }
        .padding(RickSpacing.xxs)
        .rickBarGlass(RoundedRectangle(cornerRadius: RickRadius.attach, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            if let flight { SendFlightView(flight: flight) { if self.flight?.id == flight.id { self.flight = nil } } }
        }
    }

    // MARK: actions

    private func dismissNotice() {
        if notice != nil { notice = nil } else { dictation.dismissFailure() }
    }

    private func send() {
        guard canSend else { return }
        taps += 1
        dictation.cancel()
        onSend()
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let sent = attachments
        let answering = reply?.id
        let chips = mentions
        let replacing = editing
        clearReply()
        if !words.isEmpty, !reduceMotion { flight = SendFlight(text: words) }
        text = ""
        mentions = []
        attachments = []
        editing = nil
        notice = nil
        Task {
            // A message that failed keeps its attachments in the thread, for Resend and Edit.
            if await thread.send(words, media: sent.map(\.media), staged: sent, replyTo: answering, mentions: chips, replacing: replacing) { sent.forEach(ComposerStaging.discard) }
        }
    }

    /// Drops the edit and what was put back in the field for it.
    private func cancelEdit() {
        editing = nil
        text = ""
        mentions = []
        discardAttachments()
    }

    private func stop() {
        stops += 1
        thread.stop()
    }

    /// Sends the words to the reply that is running. A reply being answered stays chosen, since a message in progress cannot carry it.
    private func queue() {
        guard attachments.isEmpty, importing == 0 else {
            notice = String(localized: "Attachments can’t join a reply in progress. Remove them, or wait for the reply.")
            return
        }
        dictation.cancel()
        if let failure = thread.queue(text, mentions: mentions) {
            notice = failure
            return
        }
        queues += 1
        text = ""
        mentions = []
        notice = nil
    }

    /// Puts a queued message back in the field, in front of what is there.
    private func unqueue(_ item: SteerQueue.Item) {
        guard let words = thread.unqueue(item.id) else { return }
        text = text.isEmpty ? words : words + "\n\n" + text
        focused.wrappedValue = true
    }

    // MARK: suggestions

    private func step(_ delta: Int) -> KeyPress.Result {
        let count = suggestions.count
        guard count > 0 else { return .ignored }
        highlighted = (min(highlighted, count - 1) + delta + count) % count
        return .handled
    }

    /// Tab takes the highlighted row. Return does too once something is typed after the `/` or `@`, and a bare one is an ordinary newline.
    private func acceptHighlighted(needsQuery: Bool) -> KeyPress.Result {
        let rows = suggestions
        guard !rows.isEmpty, !needsQuery || !(ComposerTrigger(text: text)?.query.isEmpty ?? true) else { return .ignored }
        accept(rows[min(highlighted, rows.count - 1)])
        return .handled
    }

    private func accept(_ row: ComposerSuggestion) {
        switch row.pick {
        case .command(let command): run(command)
        case .mention(let mention):
            guard case .mention(let head, _)? = ComposerTrigger(text: text) else { return }
            text = head + MentionedText.token(mention) + " "
            mentions.append(mention)
        }
    }

    private func run(_ command: PhoneCommand) {
        text = ""
        if command == .clear { return clearReply() }
        let compact = sizeClass != .regular
        if command != .chat { focused.wrappedValue = false }
        app.choose {
            switch command {
            case .chat: Task { if let id = await app.chats.newSideChat() { await app.thread.show(segment: id) } }
            case .routines: app.showPanel(compact: compact, page: .routines)
            case .goals: app.showPanel(compact: compact, page: .goals)
            case .memory: app.showPanel(compact: compact, page: .memory)
            case .settings: app.showPanel(compact: compact, page: .settings)
            case .browser: app.showBrowser()
            case .mac: app.present(.yourMac)
            case .screen: app.watch(.display)
            case .clear: break
            }
        }
    }

    /// Dictation fills the field after what is already there. The keyboard goes down so the words are in view; touching the field takes over from the voice.
    private func toggleDictation() {
        taps += 1
        if dictation.isListening { dictation.stop(); return }
        focused.wrappedValue = false
        let base = text.trimmingCharacters(in: .whitespacesAndNewlines)
        notice = nil
        dictation.start { spoken in text = base.isEmpty ? spoken : base + " " + spoken }
    }

    /// Long-pressing the mic opens the voice conversation.
    private func openVoice() {
        dictation.cancel()
        focused.wrappedValue = false
        app.present(.voice)
    }

    private func remove(_ attachment: ComposerAttachment) {
        attachments.removeAll { $0.id == attachment.id }
        ComposerStaging.discard(attachment)
        notice = nil
    }

    private func discardAttachments() {
        attachments.forEach(ComposerStaging.discard)
        attachments = []
        notice = nil
    }

    /// Stages the picks in the background and shows them as they land. Picks past the limit are dropped, and a pick that cannot be read is named.
    private func add(count: Int, stage: @escaping () async -> [Result<ComposerAttachment, StagingFailure>]) {
        importing += count
        notice = nil
        Task {
            let results = await stage()
            importing -= count
            land(results)
        }
    }

    private func land(_ results: [Result<ComposerAttachment, StagingFailure>]) {
        var failed: [String] = []
        var dropped = 0
        for result in results {
            switch result {
            case .success(let attachment):
                if attachments.count < Self.maxAttachments { attachments.append(attachment) } else { dropped += 1; ComposerStaging.discard(attachment) }
            case .failure(let failure):
                failed.append(failure.name)
            }
        }
        if dropped > 0 { notice = Self.limitNotice }
        else if !failed.isEmpty { notice = String(localized: "Couldn't attach \(failed.joined(separator: ", ")).") }
    }

    struct StagingFailure: Error { let name: String }

    @concurrent private static func stage(_ items: [PhotosPickerItem]) async -> [Result<ComposerAttachment, StagingFailure>] {
        var results: [Result<ComposerAttachment, StagingFailure>] = []
        for item in items {
            if let picked = try? await item.loadTransferable(type: PickedPhoto.self) {
                results.append(.success(picked.attachment))
            } else {
                results.append(.failure(StagingFailure(name: String(localized: "a photo"))))
            }
        }
        return results
    }

    @concurrent private static func stage(_ urls: [URL]) async -> [Result<ComposerAttachment, StagingFailure>] {
        urls.map { url in
            do { return .success(try ComposerStaging.copy(url, scoped: true)) } catch { return .failure(StagingFailure(name: url.lastPathComponent)) }
        }
    }

    @concurrent private static func stage(_ image: UIImage) async -> Result<ComposerAttachment, StagingFailure> {
        let name = "Photo \(Int(Date.now.timeIntervalSince1970)).jpg"
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let shrink = min(1, Self.cameraLongEdge / max(pixels.width, pixels.height))
        let size = CGSize(width: pixels.width * shrink, height: pixels.height * shrink)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: Self.cameraQuality) { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard let staged = try? ComposerStaging.write(jpeg: jpeg, named: name) else {
            return .failure(StagingFailure(name: String(localized: "a photo")))
        }
        return .success(staged)
    }
}

/// What the message was as it left the field, rising out of it for a moment as the bubble lands in the transcript.
private struct SendFlight: Identifiable {
    let id = UUID()
    let text: String
}

private struct SendFlightView: View {
    let flight: SendFlight
    let finish: () -> Void
    @State private var risen = false
    @ScaledMetric(relativeTo: .body) private var rise = RickSize.hitTarget + RickSpacing.lg

    var body: some View {
        Text(verbatim: flight.text)
            .font(.rickBody)
            .foregroundStyle(Color.rickOnAccent)
            .lineLimit(2)
            .padding(.horizontal, RickSpacing.md)
            .padding(.vertical, RickSpacing.xs)
            .background(Color.rickAccent, in: RoundedRectangle(cornerRadius: RickRadius.attach, style: .continuous))
            .scaleEffect(risen ? RickMotion.pressScale : 1, anchor: .bottomTrailing)
            .offset(y: risen ? -rise : 0)
            .opacity(risen ? 0 : 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task {
                withAnimation(.spring(RickMotion.calm)) { risen = true }
                try? await Task.sleep(for: .seconds(RickMotion.calm.settlingDuration))
                finish()
            }
    }
}

/// What went wrong with the message or the microphone, with the way out where there is one: Settings for a permission, or the x.
private struct ComposerNotice: View {
    let message: String
    let opensSettings: Bool
    let dismiss: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                Image(systemName: RickTone.error.symbol).foregroundStyle(Color.rickError).accessibilityHidden(true)
                Text(verbatim: message)
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                RickCloseButton(Text("Dismiss"), action: dismiss)
            }
            if opensSettings {
                Button { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } } label: { Text("Open Settings") }
                    .buttonStyle(.rick(.secondary, size: .compact))
            }
        }
        .padding(.horizontal, RickSpacing.md)
        .padding(.vertical, RickSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous).fill(Color.rickError.opacity(RickOpacity.wash)))
        .accessibilityElement(children: .contain)
    }
}

/// Dictate, send and stop are one button in one place. Its glyph is replaced as the state changes and the circle never moves.
private struct SendStopButton: View {
    enum Slot: Equatable {
        case dictate(listening: Bool)
        case send
        /// Rick is working and there is text: it waits for the reply to take it in.
        case queue
        case stop
    }

    let slot: Slot
    let dictation: Dictation
    let enabled: Bool
    let send: () -> Void
    let queue: () -> Void
    let stop: () -> Void
    let dictate: () -> Void
    let voice: () -> Void
    @ScaledMetric(relativeTo: .body) private var side = RickSize.hitTarget

    var body: some View {
        let extent = min(max(side, RickSize.hitTarget), RickSize.hitTarget * RickComposer.maxButtonScale) - 2 * RickSpacing.xxs
        Button(action: action) {
            Image(systemName: symbol)
                .font(.rickRowEmphasis)
                .foregroundStyle(glyph)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: extent, height: extent)
                .background(fill, in: Circle())
                .background { if case .dictate(listening: true) = slot { ListeningRing(dictation: dictation) } }
        }
        .buttonStyle(.rick(.ghost, size: .bare))
        .disabled(slot == .send && !enabled)
        .keyboardShortcut(slot == .send || slot == .queue ? KeyboardShortcut(.return, modifiers: .command) : nil)
        .rickAnimation(.morph, value: slot)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
        .contextMenu {
            if case .dictate = slot { Button("Voice mode", systemImage: "waveform", action: voice) }
        }
        .accessibilityAction(named: Text("Voice mode")) { if case .dictate = slot { voice() } }
        .accessibilityIdentifier(identifier)
    }

    private func action() {
        switch slot {
        case .dictate: dictate()
        case .send: send()
        case .queue: queue()
        case .stop: stop()
        }
    }

    private var hint: Text {
        switch slot {
        case .stop: Text("Stops Rick's reply")
        case .queue: Text("Rick reads it at his next step")
        case .dictate, .send: Text(verbatim: "")
        }
    }

    private var symbol: String {
        switch slot {
        case .dictate(let listening): listening ? "mic.fill" : "mic"
        case .send, .queue: "arrow.up"
        case .stop: "stop.fill"
        }
    }

    private var glyph: Color {
        if case .dictate(listening: false) = slot { .rickTextSecondary } else { .rickOnAccent }
    }

    private var fill: Color {
        if case .dictate(listening: false) = slot { .rickSurfaceActive } else { .rickAccent }
    }

    private var label: Text {
        switch slot {
        case .dictate(let listening): listening ? Text("Stop dictating") : Text("Dictate")
        case .send: Text("Send")
        case .queue: Text("Queue message")
        case .stop: Text("Stop")
        }
    }

    private var identifier: String {
        switch slot {
        case .dictate: "composerMic"
        case .send: "composerSend"
        case .queue: "composerQueue"
        case .stop: "composerStop"
        }
    }
}

/// A halo that swells with how loud the voice is. Its own view, so the level changing redraws only this and not the bar.
private struct ListeningRing: View {
    let dictation: Dictation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let level = reduceMotion ? 0.5 : CGFloat(dictation.level)
        Circle()
            .fill(Color.rickAccent.opacity(0.25))
            .scaleEffect(1 + 0.4 * level)
            .animation(RickMotion.micro, value: level)
            .accessibilityHidden(true)
    }
}
