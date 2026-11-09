import AppKit
import RChat
import RStore
import SwiftUI

/// The one persistent glass pill: the composer's text field between its buttons, or whatever `PillState` calls for.
/// A state change runs `RickMotion.Pill`'s clock: content fades out, then size, shape and the buttons move together on one
/// spring, and the new content fades in during the last part, so the whole change lands at `RickMotion.Pill.total`.
/// One view serves the open panel's slot and the pill floating below the closed notch, so a pill that is already out rides into the slot as the panel opens.
struct NotchComposer: View {
    @Bindable var chat: ChatStore
    var voice: VoiceController?
    /// The loudness of Rick's speech, 0...1, for the speaking pill.
    var speechLevel: () -> Float = { 0 }
    let state: PillState
    /// The whole composer, buttons included, and the most any state may be wide.
    let width: CGFloat
    /// Progress of the drop out of the notch, see `DropPose`; 1 is at rest.
    var drop = 1.0
    /// Floating below the closed notch: it is pulled out of the notch as black liquid. Its buttons stay mounted, merged into the pill,
    /// because adding glass to the live container as the panel opens, or removing it as the panel closes, updates the glass twice in one frame.
    var detached = false
    /// The closed notch the drop comes from.
    var notch = CGSize.zero
    /// Keyboard capture is on, so focus may return to the field.
    var canFocus = false
    var card: AttachCard?
    /// Something can be stopped (a run, or Rick speaking), and what stopping does.
    var stoppable = false
    var onStop: () -> Void = {}
    /// What the canvas leaves for the sheet and for an approval card under the pill.
    var attachRoom = AttachRoom()
    /// What a tap on the status does; nil leaves the status inert.
    var onOpen: (() -> Void)?
    var onContinue: () -> Void = {}
    var onBackToLatest: () -> Void = {}
    /// The tallest the text field has been, for the zone the panel reserves under it.
    var onTrayHeight: (CGFloat) -> Void = { _ in }
    /// The `@` list is showing, so the panel keeps its zone and room for it.
    var onMentionOpen: (Bool) -> Void = { _ in }

    /// Size is one value and the buttons rest or merge with it, so everything that moves does so in one transaction on one curve.
    private struct Layout: Equatable {
        var size = CGSize.zero
        var buttons = true
    }

    @State private var inputFocused = false
    @State private var editor = ComposerEditor()
    /// The typed text from the last chip to the caret, which the `@` token is read from.
    @State private var mentionContext = ""
    /// What is drawn, which trails `state` by the fade-out; nil until the first frame.
    @State private var shown: PillState?
    @State private var contentOn = true
    @State private var layout = Layout()
    @State private var placed = false
    /// The size of `state`'s content, measured on a hidden copy.
    @State private var ideal = CGSize.zero
    @State private var fieldHeight: CGFloat = 0
    @State private var rowHeight: CGFloat = 0
    /// The attach sheet is over the row: the pill and the end button leave, and the field gives up focus.
    @State private var covered = false
    /// Buttons budding out of the pill or merging into it move through their reach, so the container fuses at its full distance until they settle.
    @State private var morphing = false
    @State private var pointer = HoverHold()
    @State private var change: Task<Void, Never>?
    @State private var resize: Task<Void, Never>?
    /// The index's or Spotlight's files for the current `@` query; apps and skills are matched live from their own lists.
    @State private var files: [MentionItem] = []
    /// Attachments, People, Photos and Windows for the current query.
    @State private var categories: [MentionItem] = []
    /// The saved attachments, read once per `@` session: sending or closing the token clears them, and nothing else can change them meanwhile.
    @State private var savedAttachments: [SavedAttachment]?
    /// Bumped when a permission prompt closes, so the categories are read again.
    @State private var accessChanges = 0
    /// The row the keyboard or pointer is on, by id so a refreshed list keeps it; nil means the first row.
    @State private var highlighted: String?
    /// Esc hides the list for the token being typed; the next token brings it back.
    @State private var mentionDismissed = false
    @ScaledMetric(relativeTo: .body) private var markSide = RickSize.fieldMark
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func pillWidth(in width: CGFloat) -> CGFloat {
        max(NotchMetrics.composerButton, width - 2 * (NotchMetrics.composerButton + NotchMetrics.composerGap))
    }

    private var hovered: Bool { pointer.isOver }
    /// The panel has the keyboard, so Esc stops a run; a floating pill's does not.
    private var escStops: Bool { !detached && canFocus }
    private var displayed: PillState { shown ?? state }
    private var inComposer: Bool { displayed == .composer }
    private var radius: CGFloat { displayed.isCard ? NotchMetrics.cardRadius : NotchMetrics.composerRadius }
    private var micMode: Bool { !chat.canSend && voice != nil }
    /// Reduce Motion fades the pill in place instead of dropping it.
    private var faded: Bool { detached && reduceMotion && drop < 1 }
    private var gooey: Bool { detached && !reduceMotion }
    private var limits: CGSize { CGSize(width: width, height: attachRoom.below) }
    /// The `@` token being typed, while the field is up, uncovered and not dismissed.
    private var mention: MentionTrigger? {
        guard inComposer, !covered, !mentionDismissed else { return nil }
        return MentionTrigger.parse(mentionContext)
    }
    private var fileQuery: String? {
        guard let query = mention?.query, !query.isEmpty else { return nil }
        return query
    }
    private var mentionRows: [MentionRow] {
        guard let query = mention?.query else { return [] }
        let skills = chat.core.enabledSkills.map { MentionItem(group: .skills, title: $0.name, detail: $0.description) }
        return MentionMatcher.rows(for: query, in: files + skills + AppCatalog.shared.apps + categories)
    }
    private var mentionSeams: MentionSeams { .live(database: chat.core.database, store: AttachmentStore(directory: chat.core.home.attachments)) }
    private var activeRow: MentionRow? { mentionRows.first { $0.id == highlighted } ?? mentionRows.first }
    /// The list sits under the field and may use what the canvas leaves below it, less the gap.
    private var mentionMaxHeight: CGFloat { max(0, min(NotchMetrics.mentionMaxHeight, attachRoom.below - rowHeight - RickSpacing.xs)) }

    private func fit(_ pill: PillState) -> Layout {
        Layout(size: PillFit.size(pill, ideal: ideal, fieldHeight: fieldHeight, maxWidth: width, maxHeight: attachRoom.below), buttons: pill == .composer)
    }

    var body: some View {
        GlassEffectContainer(spacing: morphing || !layout.buttons ? RickLiquid.mergeDistance : NotchMetrics.composerRestSpacing) {
            ZStack(alignment: .top) {
                pill.covered(covered || faded)
                HStack(spacing: 0) {
                    leading
                    Spacer(minLength: 0)
                    trailing
                }
                .accessibilityHidden(detached)
            }
            .frame(width: width)
            .onHover { pointer.set($0) }
            // Opening or closing the panel moves the row out from under a still pointer, which reports no exit.
            .onChange(of: detached) { pointer.reset() }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeight = $0 }
            .modifier(DropFollow(part: .pill, progress: drop))
        }
        .overlay(alignment: .top) {
            if gooey { DropGoo(progress: drop, notch: notch, pill: layout.size, radius: radius) }
        }
        .overlay(alignment: .topLeading) {
            Group {
                if mention != nil {
                    MentionList(rows: mentionRows, highlighted: activeRow?.id, maxHeight: mentionMaxHeight,
                                onHover: { highlighted = $0 }, onPick: accept)
                        .frame(width: width)
                        .offset(y: rowHeight + RickSpacing.xs)
                }
            }
            .rickAnimation(RickMotion.content, value: mention != nil)
        }
        .frame(width: width)
        // Outside the row's glass container, so the sheet never fuses with it.
        .background(alignment: .topLeading) {
            if let card, card.isMounted {
                // The sheet hangs from the [+] button's top, the capsule's top edge, so it is one button tall for the sheet's own math.
                AttachCardView(card: card, chat: chat, room: attachRoom, width: width, rowHeight: NotchMetrics.composerButton)
                    .offset(y: NotchMetrics.composerButton)
            }
        }
        .background(alignment: .top) {
            PillContent(state: state, chat: chat, voice: voice, speechLevel: speechLevel, width: width, escStops: escStops, sizing: true, pointerOver: hovered)
                .fixedSize(horizontal: !state.isCard, vertical: true)
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { ideal = $0 }
        }
        .onAppear {
            shown = state
            if state == .composer { place() }
            focus()
        }
        .onChange(of: state) { _, new in morph(to: new) }
        .onChange(of: ideal) {
            if !placed { place() } else if shown == state { pointerFollows ? follow() : settle() }
        }
        .onChange(of: limits) { if placed { refit() } }
        .onChange(of: fieldHeight) {
            onTrayHeight(fieldHeight)
            if placed, inComposer, !morphing { place() }
        }
        .task(id: card?.isOpen == true) {
            if card?.isOpen == true { covered = true; inputFocused = false } else {
                guard (try? await Task.sleep(for: .seconds(RickMotion.Pill.total - RickMotion.Pill.fadeIn))) != nil else { return }
                covered = false
                focus()
            }
        }
        .onChange(of: canFocus) { focus() }
        .onChange(of: card?.isPicking) { _, picking in
            if picking == false { focus() }
        }
        .onChange(of: MentionTrigger.parse(mentionContext)) { old, new in
            if let old, let new, new.isSameToken(as: old) { return }
            mentionDismissed = false
        }
        .onChange(of: mention != nil, initial: true) { _, open in
            onMentionOpen(open)
            if !open { (highlighted, savedAttachments) = (nil, nil) }
        }
        .onDisappear { onMentionOpen(false) }
        .task(id: fileQuery) {
            guard let fileQuery else { files = []; return }
            guard (try? await Task.sleep(for: .milliseconds(150))) != nil else { return }
            let hits = await FileSearch.findHits(fileQuery)
            guard !Task.isCancelled else { return }
            files = hits.map(MentionItem.init)
        }
        .task(id: mention.map { "\(accessChanges)|\($0.query)" }) {
            guard let query = mention?.query else { categories = []; return }
            guard (try? await Task.sleep(for: .milliseconds(150))) != nil else { return }
            var seams = mentionSeams
            let saved = if let savedAttachments { savedAttachments } else { await seams.recentAttachments() }
            guard !Task.isCancelled else { return }
            seams.recentAttachments = { saved }
            savedAttachments = saved
            let found = await MentionCategories.items(for: query, seams: seams)
            guard !Task.isCancelled else { return }
            categories = found
        }
    }

    // MARK: - Clock

    /// t=0 fades the old content out; at `fadeOut` the new state's size and the buttons start to move; the content returns for the last `fadeIn`.
    private func morph(to new: PillState) {
        if new != .composer { inputFocused = false }
        change?.cancel()
        resize?.cancel()
        change = Task {
            contentOn = false
            try? await Task.sleep(for: .seconds(RickMotion.Pill.fadeOut))
            guard !Task.isCancelled else { return }
            shown = new
            morphing = true
            withAnimation(reduceMotion ? RickMotion.Pill.reduced : RickMotion.Pill.spring) { layout = fit(new) }
            focus()
            try? await Task.sleep(for: .seconds(RickMotion.Pill.morph - RickMotion.Pill.fadeIn))
            guard !Task.isCancelled else { return }
            contentOn = true
            try? await Task.sleep(for: .seconds(RickMotion.Pill.fadeIn))
            if !Task.isCancelled { morphing = false }
        }
    }

    /// Takes the current fit at once, for the first frame and for the text field growing as you type.
    private func place() {
        placed = true
        withTransaction(Transaction(animation: nil)) { layout = fit(displayed) }
    }

    private func refit(_ spring: Animation = RickMotion.Pill.resize) {
        withAnimation(reduceMotion ? RickMotion.Pill.reduced : spring) { layout = fit(displayed) }
    }

    private var pointerFollows: Bool { ContinuousClock.now - pointer.changedAt < RickMotion.Pill.hoverFollow }

    /// Stop coming or going is the pointer's doing and answers at once, on the spring its button rides.
    private func follow() {
        resize?.cancel()
        refit(RickMotion.Pill.hover)
    }

    /// A new label inside the same state waits for a quiet moment before the pill follows it, so a quick run of tools does not make it jitter.
    private func settle() {
        resize?.cancel()
        resize = Task {
            try? await Task.sleep(for: RickMotion.Pill.settle)
            if !Task.isCancelled { refit() }
        }
    }

    // MARK: - Pill

    /// SwiftUI content softens as it fades; the AppKit text field cannot take a blur, so it only fades.
    private var contentBlur: CGFloat { contentOn || reduceMotion ? 0 : RickMotion.Pill.blur }

    private var pill: some View {
        ZStack {
            field
            PillContent(state: displayed, chat: chat, voice: voice, speechLevel: speechLevel, width: width, escStops: escStops, onOpen: onOpen, onContinue: onContinue, onBackToLatest: onBackToLatest, pointerOver: hovered)
                .blur(radius: contentBlur)
        }
        .opacity(contentOn ? 1 : 0)
        .rickAnimation(contentOn ? RickMotion.Pill.fadeInAnimation : RickMotion.Pill.fadeOutAnimation, value: contentOn)
        .modifier(DropFollow(part: .content, progress: drop))
        .frame(width: layout.size.width, height: inComposer ? nil : layout.size.height)
        // A tall draft pushes the pill taller as you type; leaving the composer collapses the field and the pill follows `layout`.
        .frame(minHeight: layout.size.height)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .simultaneousGesture(TapGesture().onEnded { card?.close() })
        .rickGlass(DropPillShape(progress: gooey ? drop : 1, notch: notch.width, radius: radius))
    }

    /// Rick's mark centered on the field's first line, which a hidden line of body text sizes. Decorative: the field is labeled.
    private var fieldMark: some View {
        Text(" ").font(.rickInput).hidden()
            .padding(.vertical, ComposerNSTextView.verticalInset)
            .frame(width: markSide)
            .overlay { if inComposer { displayed.mark(speechLevel: speechLevel).frame(width: markSide, height: markSide) } }
            // Centred in the capsule's left cap, where the status pill's mark sits too.
            .padding(.leading, max(0, (NotchMetrics.composerButton - markSide) / 2))
            .accessibilityHidden(true)
    }

    private var field: some View {
        HStack(alignment: .top, spacing: 0) {
            fieldMark
            ComposerTextView(draft: $chat.draft, focused: $inputFocused, isEditable: inComposer && !covered, editor: editor,
                             draftID: chat.draftID, canAttach: chat.phase == .idle, attachCharacters: chat.attachCharacters,
                             onCaret: { if mentionContext != $0 { mentionContext = $0 } }, onNotice: { chat.errorText = $0 },
                             onReturn: submit, onTab: acceptActive, onMove: moveHighlight, onEscape: dismissMention)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldHeight = $0 }
        }
            // Mounted in every state, so the draft survives; collapsed so a tall one does not keep the pill tall under Stop.
            .frame(height: inComposer ? nil : 0)
            .opacity(inComposer ? 1 : 0)
            .allowsHitTesting(inComposer && !covered)
            .accessibilityHidden(!inComposer)
    }

    // The keys the editor hands up: Return sends (Shift+Return is a newline, which the editor handles), Tab, arrows and Esc work the `@` list.

    private func submit() -> Bool {
        if state != .composer { return false }
        if let mention, let row = activeRow,
           MentionMatcher.returnAccepts(query: mention.query, chosen: row.id == highlighted) {
            accept(row)
            return true
        }
        send()
        return true
    }

    private func acceptActive() -> Bool {
        guard let row = activeRow else { return false }
        accept(row)
        return true
    }

    private func dismissMention() -> Bool {
        guard mention != nil else { return false }
        mentionDismissed = true
        return true
    }

    // MARK: - Buttons

    /// While the card is mounted its glass is this button's, grown or shrinking home; the slot stays empty so nothing beside it moves.
    @ViewBuilder private var leading: some View {
        if card?.isMounted == true {
            Color.clear.frame(width: NotchMetrics.composerButton, height: NotchMetrics.composerButton)
                .contentShape(Circle())
                .onTapGesture { if card?.isOpen == false { card?.open(characters: chat.attachCharacters) } }
        } else {
            button(symbol: "plus", label: "Attach files", help: "Attach images, documents or text files", side: 1) { card?.open(characters: chat.attachCharacters) }
        }
    }

    /// With nothing to send, hovering the row while Rick works or speaks turns the end button into Stop.
    private var trailing: some View {
        let dictate: LocalizedStringKey = chat.core.voiceEnabled ? "Click to dictate, or hold \(chat.core.voiceKey.label)" : "Click to dictate"
        if stoppable, hovered, !chat.canSend {
            return button(symbol: "stop.fill", label: "Stop", help: "Stop (Esc)", side: -1, action: onStop)
        }
        return button(symbol: micMode ? "mic.fill" : "arrow.up", label: micMode ? "Dictate" : "Send message",
                      help: micMode ? dictate : nil, tint: micMode || !chat.canSend ? nil : .rickAccent, enabled: micMode || chat.canSend, side: -1) {
            if micMode { voice?.begin() } else { send() }
        }
    }

    /// `side` is the pill's direction from the button. A button rests at the composer's end and buds out of the pill, merging into its middle.
    private func button(symbol: String, label: LocalizedStringKey, help: LocalizedStringKey?, tint: Color? = nil, enabled: Bool = true,
                        side: CGFloat, action: @escaping () -> Void) -> some View {
        let rest = layout.buttons
        let away = rest || reduceMotion
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: NotchMetrics.composerGlyph, weight: .medium))
                .contentTransition(.symbolEffect(.replace))
                .rickAnimation(.snap, value: symbol)
                .foregroundStyle(Color.rickTextPrimary.opacity(enabled ? 1 : RickOpacity.disabled))
                .opacity(rest && contentOn ? 1 : 0)
                .blur(radius: contentBlur)
                .rickAnimation(contentOn ? RickMotion.Pill.fadeInAnimation : RickMotion.Pill.fadeOutAnimation, value: contentOn)
                .frame(width: NotchMetrics.composerButton, height: NotchMetrics.composerButton)
                .rickGlass(Circle(), tint: tint?.opacity(rest ? 1 : 0), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled || !rest || state != .composer)
        .allowsHitTesting(rest)
        .rickLiquidScale(away ? 1 : 0.01)
        .offset(x: away ? 0 : side * (width - NotchMetrics.composerButton) / 2)
        .covered(covered || reduceMotion && !rest)
        .help(help ?? label)
        .accessibilityLabel(label)
    }

    private func send() {
        guard state == .composer else { return }
        if chat.phase == .responding { chat.queueDraft() } else { chat.send() }
        focus()
    }

    private func moveHighlight(_ step: Int) -> Bool {
        let rows = mentionRows
        guard !rows.isEmpty else { return recallLastPrompt(step) }
        let index = rows.firstIndex { $0.id == highlighted } ?? 0
        highlighted = rows[min(max(index + step, 0), rows.count - 1)].id
        return true
    }

    /// Up on an empty draft brings back the last message sent, chips included, with the caret at its end.
    private func recallLastPrompt(_ step: Int) -> Bool {
        guard step < 0, !chat.hasDraft, let last = chat.messages.last(where: { $0.role == .user }) else { return false }
        chat.draft = last.segments
        return true
    }

    /// A file becomes an attachment chip when the attachment loader takes it; anything else, or a file too big for it, becomes a file chip that gives the agent's tools its path.
    /// An app or skill becomes a chip whose text is what the model reads: `$name` is how a skill is picked in a message.
    private func accept(_ row: MentionRow) {
        guard let mention else { return }
        guard row.item.access == .ready else { resolveAccess(row.item); return }
        highlighted = nil
        let anchor = editor.removeToken("@" + mention.query)
        switch row.item.group {
        case .files:
            let path = row.item.detail
            let draft = chat.draftID
            Task {
                let url = URL(fileURLWithPath: path)
                let attachment = await AttachmentLoader.loadOffMain(url: url, characters: chat.attachCharacters)
                guard chat.draftID == draft else { return }
                if let attachment, chat.phase == .idle { insert([.attachment(attachment), .text(" ")], at: anchor); return }
                if attachment == nil, let notice = AttachmentLoader.cloudNotice(for: url) { chat.errorText = notice }
                insert([.mention(Mention(kind: .file, name: URL(fileURLWithPath: path).lastPathComponent, text: path)), .text(" ")], at: anchor)
            }
        case .skills: insert([.mention(Mention(kind: .skill, name: row.item.title, text: "$\(row.item.title)")), .text(" ")], at: anchor)
        case .apps: insert([.mention(Mention(kind: .app, name: row.item.title, text: "Use the \(row.item.title) app")), .text(" ")], at: anchor)
        case .attachments, .people, .photos, .windows:
            let (item, draft, seams) = (row.item, chat.draftID, mentionSeams)
            let (vision, characters) = (chat.core.supportsImages, MentionCategories.characters(contextTokens: chat.core.contextSize))
            Task {
                let payload = await MentionCategories.payload(for: item, seams: seams, vision: vision, characters: characters)
                guard chat.draftID == draft else { return }
                var chips: [ComposerSegment] = []
                if chat.phase == .idle { chips = payload.attachments.flatMap { [.attachment($0), .text(" ")] } }
                if !payload.text.isEmpty { chips += [.mention(Mention(kind: item.group.mentionKind, name: item.title, text: payload.text)), .text(" ")] }
                insert(chips, at: anchor)
            }
        }
        focus()
    }

    /// Text typed while a mention loaded stays after it.
    private func insert(_ segments: [ComposerSegment], at anchor: Int?) {
        editor.insert(segments, at: anchor)
    }

    /// A row that asks for a permission asks once, on the user's pick; one that says it was refused opens the Settings pane. The typed token stays.
    private func resolveAccess(_ item: MentionItem) {
        if item.access == .denied {
            if let url = MentionCategories.settingsURL(for: item.group) { NSWorkspace.shared.open(url) }
            return
        }
        let seams = mentionSeams
        Task {
            await MentionCategories.requestAccess(for: item.group, seams: seams)
            accessChanges += 1
        }
    }

    private func focus() { if canFocus, state == .composer, !covered { inputFocused = true } }
}

// MARK: - Detach

/// Where the drop is, from one progress value on a linear clock: 0 is the pill tucked behind the notch's bottom edge, 1 is at rest.
/// `DropCurve` carries the weight; the neck, the black turning to glass and the content are functions of the same value,
/// so an interruption continues from where it is and the close is the same poses backwards.
nonisolated struct DropPose {
    let progress: Double
    /// How far the tucked pill's bottom edge sits behind the notch's bottom edge: deep enough that the blur between them stays under the threshold.
    static let tuck: CGFloat = 16
    /// The progress where the neck has thinned to nothing and the pill is on its own, and where the black has fully turned to glass.
    static let snapped = 0.72, landed = 0.95
    /// How far below the notch's bottom edge the pill's top edge is when the neck has let go.
    static let reach: CGFloat = 18

    private func ramp(_ from: Double, _ to: Double) -> Double {
        let t = min(max((progress - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private var travel: CGFloat { CGFloat(DropCurve.travel(progress)) }

    /// The pill's top edge below the notch's bottom edge. At rest it is `dropGap`; the host places the pill there and the view applies only the difference.
    func top(height: CGFloat) -> CGFloat { -(height + Self.tuck) + travel * (height + Self.tuck + NotchMetrics.dropGap) }

    /// The pill's top edge below the notch's bottom edge once stretched about its centre.
    func edge(height: CGFloat) -> CGFloat { top(height: height) - height * (scale(height: height).y - 1) / 2 }

    /// 1 while the neck is thick, thinning as the pill's top edge moves away from the notch's bottom edge, 0 once it has let go.
    func neck(height: CGFloat) -> CGFloat { pow(1 - min(max(edge(height: height) / Self.reach, 0), 1), 1.5) }
    /// How much of the pill is still black.
    var black: Double { 1 - ramp(Self.snapped, Self.landed) }
    /// The content waits until the pill is mostly glass.
    var content: Double { ramp(0.88, 1) }

    /// Stretched thin while it pulls free (by a few points, however tall the pill), squashed wide as it overshoots the rest position.
    func scale(height: CGFloat) -> (x: CGFloat, y: CGFloat) {
        let held = min(progress / Self.snapped, 1)
        let pull = CGFloat(sin(held * .pi / 2) * (1 - ramp(Self.snapped, Self.snapped + 0.1)))
        let over = min(max((travel - 1) / 0.045, 0), 1)
        return (1 - 0.05 * pull + 0.04 * over, 1 + 0.2 * pull * min(1, 48 / height) - 0.08 * over)
    }

    /// The pill's size: narrower than the notch while it hangs from it, widening to its full width as it falls clear, and stretched or squashed.
    /// Glass inside a container ignores a scale effect, so the glass outline and the black both draw this size instead.
    func size(rest: CGSize, notch: CGFloat) -> CGSize {
        let start = min(rest.width, 0.45 * notch)
        let stretch = scale(height: rest.height)
        return CGSize(width: (start + (rest.width - start) * CGFloat(ramp(0.6, 0.8))) * stretch.x, height: rest.height * stretch.y)
    }
}

/// The pill's outline: its rounded rectangle at the size the drop gives it, centered in the pill's frame.
nonisolated struct DropPillShape: Shape {
    var progress: Double
    let notch: CGFloat
    var radius = NotchMetrics.composerRadius

    var animatableData: AnimatablePair<Double, CGFloat> {
        get { AnimatablePair(progress, radius) }
        set { (progress, radius) = (newValue.first, newValue.second) }
    }

    func path(in rect: CGRect) -> Path {
        let size = DropPose(progress: progress).size(rest: rect.size, notch: notch)
        return RoundedRectangle(cornerRadius: radius, style: .continuous)
            .path(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height))
    }
}

/// Applies one part of a `DropPose`, recomputed on every frame of the progress animation.
nonisolated struct DropFollow: ViewModifier, Animatable {
    enum Part { case pill, content }
    let part: Part
    var progress: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let pose = DropPose(progress: progress)
        if reduceMotion {
            content
        } else {
            switch part {
            case .pill:
                content.visualEffect { view, proxy in view.offset(y: pose.top(height: proxy.size.height) - NotchMetrics.dropGap) }
            case .content:
                content.opacity(pose.content)
            }
        }
    }
}

/// The black the drop is made of, drawn over the glass pill at the same rect: the notch's bottom edge, a neck and the pill as one layer,
/// blurred and cut at a threshold so they fuse like liquid, thin and let go by themselves as they part. It is opaque black on a clear canvas,
/// so it reads over any wallpaper, and the notch it hangs from is the real one. The crisp pill drawn on top keeps the exact outline the glass has
/// while the black fades, and the canvas exists only while there is black to draw.
nonisolated struct DropGoo: View, Animatable {
    var progress: Double
    let notch: CGSize
    let pill: CGSize
    var radius = NotchMetrics.composerRadius

    /// How far the neck reaches before it breaks is a few of these; the margin holds the blur.
    private static let blur: CGFloat = 10
    private static let margin = 3 * blur
    private static let neckWidth: CGFloat = 40

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    /// Straight where it leaves the notch, then flaring into the pill's top, so the blur rounds the join into a curve instead of a corner.
    private static func neck(thick: CGFloat, from top: CGFloat, pillTop: CGFloat, pillWidth: CGFloat) -> Path {
        let flare = min(thick * 1.8, pillWidth) / 2
        let base = pillTop + 2 * blur
        var path = Path()
        path.move(to: CGPoint(x: -thick / 2, y: top))
        path.addLine(to: CGPoint(x: thick / 2, y: top))
        path.addQuadCurve(to: CGPoint(x: flare, y: base), control: CGPoint(x: thick / 2, y: pillTop))
        path.addLine(to: CGPoint(x: -flare, y: base))
        path.addQuadCurve(to: CGPoint(x: -thick / 2, y: top), control: CGPoint(x: -thick / 2, y: pillTop))
        path.closeSubpath()
        return path
    }

    var body: some View {
        let pose = DropPose(progress: progress)
        let above = notch.height + NotchMetrics.dropGap + Self.margin
        if pose.black > 0, pill.width > 0 {
            Canvas { context, size in
                context.translateBy(x: size.width / 2, y: above)
                let size = pose.size(rest: pill, notch: notch.width)
                let centre = pill.height / 2 + pose.top(height: pill.height) - NotchMetrics.dropGap
                let outline = { (width: CGFloat) in
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .path(in: CGRect(x: -width / 2, y: centre - size.height / 2, width: width, height: size.height))
                }
                let pillPath = outline(size.width)
                let edge = -NotchMetrics.dropGap
                let (top, bottom) = NotchMetrics.cornerClosed

                // Filters on the context cut the layer as a whole; added inside it they would cut each shape alone.
                var liquid = context
                liquid.addFilter(.alphaThreshold(min: 0.5, color: .black))
                liquid.addFilter(.blur(radius: Self.blur))
                liquid.drawLayer { goo in
                    goo.fill(NotchShape(topCornerRadius: top, bottomCornerRadius: bottom)
                        .path(in: CGRect(x: -notch.width / 2, y: edge - notch.height, width: notch.width, height: notch.height)), with: .color(.black))
                    let thick = Self.neckWidth * pose.neck(height: pill.height)
                    if thick > 0 {
                        goo.fill(Self.neck(thick: thick, from: edge - Self.blur, pillTop: pillPath.boundingRect.minY, pillWidth: size.width), with: .color(.black))
                    }
                    if pose.progress < DropPose.snapped { goo.fill(outline(min(size.width, 0.52 * notch.width)), with: .color(.black)) }
                }
                context.fill(pillPath, with: .color(.black.opacity(pose.black)))
            }
            .frame(width: max(pill.width, notch.width) + 2 * Self.margin, height: above + pill.height * 1.3 + Self.margin)
            .offset(y: -above)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Drives the drop's progress. A new target starts from wherever the progress is, so an interruption never jumps.
@MainActor @Observable
final class ComposerDetach {
    private(set) var progress = 0.0
    /// The direction, which picks the clock: the close is quicker than the drop.
    private(set) var showing = false
    /// In the view tree: from the press until the retract has finished.
    private(set) var visible = false
    @ObservationIgnored private var walk: Task<Void, Never>?

    var curve: Animation { .linear(duration: showing ? RickMotion.Dictation.drop : RickMotion.Dictation.retract) }

    func go(_ show: Bool, reduceMotion: Bool) {
        showing = show
        walk?.cancel()
        walk = Task {
            // A pill that appears already at its target would not animate, so it is mounted at 0 for one frame first.
            if show, !visible {
                visible = true
                try? await Task.sleep(for: RickMotion.Dictation.mountFrame)
            }
            guard !Task.isCancelled else { return }
            progress = show ? 1 : 0
            guard !show else { return }
            try? await Task.sleep(for: .seconds(reduceMotion ? RickMotion.Dictation.fade : RickMotion.Dictation.retract))
            if !Task.isCancelled { visible = false }
        }
    }

    /// Out at rest at once, for a pill that leaves the open panel's slot and must not go behind the notch first.
    func rest() {
        walk?.cancel()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { (showing, visible, progress) = (true, true, 1) }
    }

    /// Gone at once, for when the open panel takes the composer's place.
    func reset() {
        walk?.cancel()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { (showing, visible, progress) = (false, false, 0) }
    }
}

/// Whether the pointer is over something, letting go `hold` after it leaves and not at all if it comes back first.
@MainActor @Observable
final class HoverHold {
    private(set) var isOver = false
    @ObservationIgnored private(set) var changedAt = ContinuousClock.now
    @ObservationIgnored private var leaving: Task<Void, Never>?

    func set(_ inside: Bool, hold: Duration = RickMotion.Pill.hoverHold) {
        leaving?.cancel()
        if inside { change(true) } else if isOver {
            leaving = Task {
                try? await Task.sleep(for: hold)
                if !Task.isCancelled { change(false) }
            }
        }
    }

    /// Lets go at once, for a pointer that has been moved out from under without an exit.
    func reset() {
        leaving?.cancel()
        change(false)
    }

    private func change(_ over: Bool) {
        guard over != isOver else { return }
        isOver = over
        changedAt = .now
    }
}

/// Which pill floats under a closed notch, and the Done it holds for a moment when a reply finishes there.
@MainActor @Observable
final class ClosedPill {
    /// What should float now, or nil.
    private(set) var target: PillState?
    /// The newest target, which the pill keeps showing while it retracts.
    private(set) var shown = PillState.thinking
    @ObservationIgnored private var hold: Task<Void, Never>?
    @ObservationIgnored private let doneHold: Duration

    init(doneHold: Duration = .seconds(1)) { self.doneHold = doneHold }

    /// The state a closed notch floats for these facts: voice only on its own display, the rest on every other display unless a panel is open elsewhere.
    static func floating(_ pill: PillState, closed: Bool, handle: Bool, voiceHere: Bool, otherOpen: Bool) -> PillState? {
        closed && !handle && pill.floatsWhenClosed && (voiceHere || !otherOpen) ? pill : nil
    }

    /// A reply that ends cleanly while its pill floats becomes Done for `doneHold`, and one that stopped at its limit becomes Stopped at its limit; anything else that takes the pill away lets it go at once, and anything new replaces either.
    func follow(_ floating: PillState?, finishedCleanly: Bool, atLimit: Bool = false) {
        hold?.cancel()
        let ended = floating == nil && (finishedCleanly || atLimit) && target?.isRunning == true
        target = ended ? (atLimit ? .limited : .done) : floating
        if let target { shown = target }
        guard ended else { return }
        hold = Task { [doneHold] in
            try? await Task.sleep(for: doneHold)
            if !Task.isCancelled { target = nil }
        }
    }
}

private extension View {
    /// Leaves the glass group and fades out while the attach sheet covers the row. The text keeps its layout, so nothing shifts.
    func covered(_ covered: Bool) -> some View {
        rickGlassHidden(covered).allowsHitTesting(!covered)
    }
}
