import PhotosUI
import RChat
import RCore
import RDesign
import RPhone
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Rick's message bar: a plus for photos, camera and files, a glass field that grows with the text, and one button that dictates, sends and, while a turn runs, stops it.
/// It sits in the chat's bottom safe area, so the keyboard lifts it and the transcript scrolls behind its glass.
struct RickComposer: View {
    let thread: ThreadModel
    let focused: FocusState<Bool>.Binding
    /// The message being answered, shown above the field and sent with the next message.
    let reply: ReplyQuote?
    let clearReply: () -> Void
    let onSend: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var side = RickSize.hitTarget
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

    private static let maxAttachments = 10

    init(thread: ThreadModel, focused: FocusState<Bool>.Binding, reply: ReplyQuote?, clearReply: @escaping () -> Void, onSend: @escaping () -> Void) {
        self.thread = thread
        self.focused = focused
        self.reply = reply
        self.clearReply = clearReply
        self.onSend = onSend
        _text = State(initialValue: thread.draft)
    }

    /// A tall field keeps the transcript in view: fewer lines in landscape and at accessibility sizes, where each line is large.
    private var maxLines: Int { verticalSizeClass == .compact ? 3 : typeSize.isAccessibilitySize ? 4 : 6 }
    private var canSend: Bool { importing == 0 && (!attachments.isEmpty || text.contains { !$0.isWhitespace }) }
    private var showsChips: Bool { !attachments.isEmpty || importing > 0 }

    private func slot(running: Bool) -> SendStopButton.Slot {
        if running { .stop } else if canSend || !Dictation.isSupported { .send } else { .dictate(listening: dictation.isListening) }
    }

    var body: some View {
        let running = thread.status.isRunning
        VStack(spacing: RickSpacing.sm) {
            if let message = notice ?? dictation.failure {
                Text(message).font(.rickFootnote).foregroundStyle(Color.rickError).frame(maxWidth: .infinity, alignment: .leading)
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
        .rickAnimation(.morph, value: reply?.id)
        .frame(maxWidth: ChatTheme.readableWidth)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, RickSpacing.lg)
        .padding(.bottom, RickSpacing.xs)
        .onChange(of: text) { _, new in thread.draft = new }
        .onChange(of: thread.segmentID) {
            dictation.cancel()
            discardAttachments()
            text = thread.draft
        }
        .onChange(of: focused.wrappedValue) { _, editing in if editing { dictation.cancel() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { dictation.cancel() } }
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
            Button { showsPhotos = true } label: { Label("Photos", systemImage: "photo.on.rectangle") }
                .accessibilityIdentifier("composerAttachPhotos")
            if CameraCapture.isAvailable {
                Button { showsCamera = true } label: { Label("Camera", systemImage: "camera") }
                    .accessibilityIdentifier("composerAttachCamera")
            }
            Button { showsFiles = true } label: { Label("Files", systemImage: "folder") }
                .accessibilityIdentifier("composerAttachFiles")
        } label: {
            RickGlassIcon(systemName: "plus", label: "Attach")
        }
        .disabled(attachments.count >= Self.maxAttachments)
        .accessibilityIdentifier("composerAttach")
    }

    private func field(running: Bool) -> some View {
        let prompt: LocalizedStringKey = dictation.isListening ? "Listening…" : "Message Rick"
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
                .accessibilityIdentifier("composerField")
            SendStopButton(slot: slot(running: running), dictation: dictation, enabled: canSend, send: send, stop: stop, dictate: toggleDictation)
        }
        .padding(RickSpacing.xxs)
        .rickBarGlass(RoundedRectangle(cornerRadius: RickRadius.attach, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            if let flight { SendFlightView(flight: flight) { if self.flight?.id == flight.id { self.flight = nil } } }
        }
    }

    // MARK: actions

    private func send() {
        guard canSend else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        dictation.cancel()
        onSend()
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let sent = attachments
        let answering = reply?.id
        clearReply()
        if !words.isEmpty, !reduceMotion { flight = SendFlight(text: words) }
        text = ""
        attachments = []
        notice = nil
        Task {
            await thread.send(words, media: sent.map(\.media), replyTo: answering)
            sent.forEach(ComposerStaging.discard)
        }
    }

    private func stop() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        thread.stop()
    }

    /// Dictation fills the field after what is already there. The keyboard goes down so the words are in view; touching the field takes over from the voice.
    private func toggleDictation() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if dictation.isListening { dictation.stop(); return }
        focused.wrappedValue = false
        let base = text.trimmingCharacters(in: .whitespacesAndNewlines)
        notice = nil
        dictation.start { spoken in text = base.isEmpty ? spoken : base + " " + spoken }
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
        if dropped > 0 { notice = String(localized: "You can attach up to \(Self.maxAttachments) items.") }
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
        guard let jpeg = image.jpegData(compressionQuality: 1), let staged = try? ComposerStaging.write(jpeg: jpeg, named: name) else {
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

/// Dictate, send and stop are one button in one place. Its glyph is replaced as the state changes and the circle never moves.
private struct SendStopButton: View {
    enum Slot: Equatable {
        case dictate(listening: Bool)
        case send
        case stop
    }

    let slot: Slot
    let dictation: Dictation
    let enabled: Bool
    let send: () -> Void
    let stop: () -> Void
    let dictate: () -> Void
    @ScaledMetric(relativeTo: .body) private var side = RickSize.hitTarget

    var body: some View {
        let extent = max(side, RickSize.hitTarget) - 2 * RickSpacing.xxs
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
        .keyboardShortcut(slot == .send ? KeyboardShortcut(.return, modifiers: .command) : nil)
        .rickAnimation(.morph, value: slot)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityLabel(label)
        .accessibilityHint(slot == .stop ? Text("Stops Rick's reply") : Text(verbatim: ""))
        .accessibilityIdentifier(identifier)
    }

    private func action() {
        switch slot {
        case .dictate: dictate()
        case .send: send()
        case .stop: stop()
        }
    }

    private var symbol: String {
        switch slot {
        case .dictate(let listening): listening ? "mic.fill" : "mic"
        case .send: "arrow.up"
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
        case .stop: Text("Stop")
        }
    }

    private var identifier: String {
        switch slot {
        case .dictate: "composerMic"
        case .send: "composerSend"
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
