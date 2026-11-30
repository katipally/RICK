import AppKit
import RChat
import RStore
import SwiftUI

/// The one persistent glass pill: the composer's text field between its buttons, or whatever `PillState` calls for.
/// A state change runs on one spring (`RickMotion.Role.morph`): the old content blurs out as the new blurs in, and size, shape and the buttons move with it.
/// `layout` owns every width, the composer's and the pill's, so nothing else animates one.
/// One view serves the open panel's slot and the pill floating below the closed notch, so a pill that is already out rides into the slot as the panel opens.
struct NotchComposer: View {
    @Bindable var chat: ChatStore
    var voice: VoiceController?
    /// The mic button starts a session through this monitor, so a click warms up like the talk key's press does.
    var pushToTalk: PushToTalkMonitor?
    /// The loudness of Rick's speech, 0...1, for the speaking pill.
    var speechLevel: () -> Float = { 0 }
    let state: PillState
    /// The whole composer, buttons included, and the most any state may be wide.
    let width: CGFloat
    /// Progress of the drop out of the notch, see `DropPose`; 1 is at rest.
    var drop = 1.0
    /// How much of the content has come in behind the drop's shape, 0 to 1.
    var dropContent = 1.0
    /// Rick is saying a reply aloud.
    var speaking = false
    /// The closed notch's reply countdown, for the draining hairline and the reading hint.
    var dwell: ClosedPill?
    /// Floating below the closed notch: it is pulled out of the notch as black ink. Its buttons stay mounted, merged into the pill,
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
    var onBackToLatest: () -> Void = {}
    /// The tallest the text field has been, for the zone the panel reserves under it.
    var onTrayHeight: (CGFloat) -> Void = { _ in }
    /// The composer's height as it is now, and zero once it leaves.
    var onHeight: (CGFloat) -> Void = { _ in }
    /// The `@` list, the `/` list or the `/routine` form is showing, so the panel keeps its zone and room for it.
    var onMentionOpen: (Bool) -> Void = { _ in }

    /// Size is one value and the buttons rest or merge with it, so everything that moves does so in one transaction on one curve.
    /// `outer` is the composer's whole width, nil until the first fit, when it is `width`.
    private struct Layout: Equatable {
        var size = CGSize.zero
        var buttons = true
        var outer: CGFloat?
    }

    @State private var inputFocused = false
    @State private var editor = ComposerEditor()
    /// The typed text from the last chip to the caret, which the `@` token is read from.
    @State private var mentionContext = ""
    @State private var triggers = ComposerTriggers()
    /// What is drawn, which trails `state` by the fade-out; nil until the first frame.
    @State private var shown: PillState?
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
    /// The open `/routine` form, which takes the list's place under the field.
    @State private var slashForm: RoutineSlashForm?
    @State private var creating = false
    @ScaledMetric(relativeTo: .body) private var markSide = RickSize.fieldMark
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.notchHost) private var host

    nonisolated static func pillWidth(in width: CGFloat) -> CGFloat {
        max(NotchMetrics.composerButton, width - 2 * (NotchMetrics.composerButton + NotchMetrics.composerGap))
    }

    private var hovered: Bool { pointer.isOver }
    /// The panel has the keyboard, so Esc stops a run; a floating pill's does not.
    private var escStops: Bool { !detached && canFocus }
    private var displayed: PillState { shown ?? state }
    private var inComposer: Bool { displayed == .composer }
    private var radius: CGFloat { displayed.isCard ? NotchMetrics.cardRadius : NotchMetrics.composerRadius }
    /// Reduce Motion fades the pill in place instead of dropping it.
    private var faded: Bool { detached && reduceMotion && drop < 1 }
    private var inked: Bool { detached && !reduceMotion }
    private var limits: CGSize { CGSize(width: width, height: attachRoom.below) }
    /// The composer's width as drawn, which follows `layout` so the buttons and the pill move together.
    private var span: CGFloat { layout.outer ?? width }
    private var morphAnimation: Animation { RickMotion.animation(.morph, reduceMotion: reduceMotion) }
    /// The `@` token being typed, while the field is up, uncovered and not dismissed.
    private var mention: MentionTrigger? {
        guard inComposer, !covered, !mentionDismissed else { return nil }
        return triggers.mention(in: mentionContext)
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
    /// The `/` word being typed, while the field is up, uncovered and not dismissed. A word that names no command shows no list and stays text.
    private var slash: SlashTrigger? {
        guard inComposer, !covered, !mentionDismissed, slashForm == nil else { return nil }
        return triggers.slash(in: chat.draft)
    }
    private var slashRows: [MentionRow] { slash.map { SlashCommand.rows(for: $0.query) } ?? [] }
    private var picking: Bool { mention != nil || !slashRows.isEmpty }
    private var pickerRows: [MentionRow] { slash == nil ? mentionRows : slashRows }
    private var activeRow: MentionRow? { active(in: pickerRows) }
    private func active(in rows: [MentionRow]) -> MentionRow? { rows.first { $0.id == highlighted } ?? rows.first }
    /// The list sits under the field and may use what the canvas leaves below it, less the gap.
    private var mentionMaxHeight: CGFloat { max(0, min(NotchMetrics.mentionMaxHeight, attachRoom.below - rowHeight - RickSpacing.xs)) }

    private func fit(_ pill: PillState) -> Layout {
        Layout(size: PillFit.size(pill, ideal: ideal, fieldHeight: fieldHeight, maxWidth: width, maxHeight: attachRoom.below), buttons: pill == .composer, outer: width)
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
                .accessibilityHidden(true, isEnabled: detached)
            }
            .frame(width: span)
            .onHover { pointer.set($0) }
            // Opening or closing the panel moves the row out from under a still pointer, which reports no exit.
            .onChange(of: detached) { pointer.reset() }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeight = $0 }
            .modifier(DropFollow(progress: drop))
        }
        .overlay(alignment: .top) {
            if inked { DropGoo(progress: drop, notch: notch, pill: layout.size, radius: radius) }
        }
        .overlay(alignment: .topLeading) {
            Group {
                if picking {
                    // Matching runs over every file, app and skill, so the rows are made once per draw.
                    let rows = pickerRows
                    MentionList(rows: rows, highlighted: active(in: rows)?.id, maxHeight: mentionMaxHeight,
                                onHover: { highlighted = $0 }, onPick: accept)
                        .frame(width: width)
                        .offset(y: rowHeight + RickSpacing.xs)
                } else if slashForm != nil {
                    RoutineSlashFormView(form: formBinding, maxHeight: mentionMaxHeight, creating: creating, onCreate: createRoutine, onCancel: closeForm)
                        .frame(width: width)
                        .offset(y: rowHeight + RickSpacing.xs)
                }
            }
            .rickAnimation(RickMotion.content, value: picking || slashForm != nil)
        }
        .frame(width: span)
        // Outside the row's glass container, so the sheet never fuses with it.
        .background(alignment: .topLeading) {
            if let card, card.isMounted {
                // The sheet hangs from the [+] button's top, the capsule's top edge, so it is one button tall for the sheet's own math.
                AttachCardView(card: card, chat: chat, room: attachRoom, width: width, rowHeight: NotchMetrics.composerButton)
                    .offset(y: NotchMetrics.composerButton)
            }
        }
        .background(alignment: .top) {
            PillContent(state: state, chat: chat, voice: voice, speechLevel: speechLevel, width: width, escStops: escStops, sizing: true, speaking: speaking, hint: dwell?.hint == true, pointerOver: hovered)
                .fixedSize(horizontal: !state.isCard, vertical: true)
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onGeometryChange(for: CGSize.self) { CGSize(width: $0.size.width.rounded(.up), height: $0.size.height.rounded(.up)) } action: { ideal = $0 }
        }
        .onAppear {
            shown = state
            if state == .composer { place() }
            focus()
        }
        .onChange(of: state) { _, new in morph(to: new) }
        .onChange(of: inputFocused) { _, focused in if focused { chat.core.warmForTurn() } }
        .onChange(of: ideal) {
            if !placed { place() } else { refit() }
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
        .onChange(of: host?.chatsMode) { refocus() }
        .onChange(of: chat.replyTarget) { _, target in if target != nil { refocus() } }
        .onChange(of: card?.isPicking) { _, picking in
            if picking == false { focus() }
        }
        .onChange(of: triggers.mention(in: mentionContext)) { old, new in
            if let old, let new, new.isSameToken(as: old) { return }
            mentionDismissed = false
        }
        .onChange(of: triggers.slash(in: chat.draft)) { old, new in
            if let old, let new, new.isSameToken(as: old) { return }
            mentionDismissed = false
        }
        .onChange(of: picking || slashForm != nil, initial: true) { _, open in
            onMentionOpen(open)
            if !open { (highlighted, savedAttachments) = (nil, nil) }
        }
        .onChange(of: layout.size.height, initial: true) { onHeight(layout.size.height) }
        .onDisappear { onMentionOpen(false); onHeight(0) }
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

    /// One transaction on the morph spring carries the new content in (the old blurs out), the pill's size and the buttons, so the change has one clock and one owner of the width.
    /// The size is the new state's as last measured; a measuring pass that follows retargets the same spring.
    private func morph(to new: PillState) {
        if new != .composer { inputFocused = false }
        change?.cancel()
        morphing = true
        withAnimation(morphAnimation) { (shown, layout) = (new, fit(new)) }
        focus()
        change = Task {
            try? await Task.sleep(for: .seconds(RickMotion.Pill.morphSpan))
            if !Task.isCancelled { morphing = false }
        }
    }

    /// Takes the current fit at once, for the first frame and for the text field growing as you type.
    private func place() {
        placed = true
        withTransaction(Transaction(animation: nil)) { layout = fit(displayed) }
    }

    /// A new label, a new tab width or Stop coming under the pointer: the pill follows on the same spring as a change of state, at once.
    private func refit() {
        let next = fit(displayed)
        guard next != layout else { return }
        withAnimation(morphAnimation) { layout = next }
    }

    // MARK: - Pill

    /// The AppKit text field cannot take a blur, so it only fades; SwiftUI content blurs out and in around the swap.
    private var pill: some View {
        ZStack(alignment: .leading) {
            field
            // Laid out at the width the pill is heading to, and anchored at the leading edge, so a growing pill unveils the content instead of squeezing it into ellipses or sliding it.
            PillContent(state: displayed, chat: chat, voice: voice, speechLevel: speechLevel, width: width, escStops: escStops, speaking: speaking, hint: dwell?.hint == true, onOpen: onOpen, onBackToLatest: onBackToLatest, pointerOver: hovered)
                .frame(width: max(layout.size.width, min(ideal.width, width)), alignment: .leading)
                .transaction(value: layout.size.width) { $0.animation = nil }
                .id(displayed.isMarkLed ? "mark" : displayed.contentIdentity)
                .transition(RickMotion.swap(reduceMotion: reduceMotion))
        }
        .modifier(DropContent(progress: dropContent))
        .frame(width: layout.size.width, height: inComposer ? nil : layout.size.height, alignment: .leading)
        // A tall draft pushes the pill taller as you type; leaving the composer collapses the field and the pill follows `layout`.
        .frame(minHeight: layout.size.height)
        .overlay(alignment: .bottom) {
            if let dwell { DwellHairline(source: dwell).padding(.horizontal, radius) }
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .simultaneousGesture(TapGesture().onEnded { card?.close() })
        .rickGlass(DropPillShape(progress: inked ? drop : 1, notch: notch.width, radius: radius))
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
                             onReturn: submit, onTab: acceptActive, onMove: moveHighlight, onEscape: dismissTransient)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldHeight = $0 }
        }
            // Mounted in every state, so the draft survives; collapsed so a tall one does not keep the pill tall under Stop.
            .frame(height: inComposer ? nil : 0)
            .opacity(inComposer ? 1 : 0)
            .allowsHitTesting(inComposer && !covered)
            .accessibilityHidden(true, isEnabled: !inComposer)
    }

    // The keys the editor hands up: Return sends (Shift+Return is a newline, which the editor handles), Tab, arrows and Esc work the `@` list.

    private func submit() -> Bool {
        if let query = mention?.query ?? slash?.query, let row = activeRow,
           MentionMatcher.returnAccepts(query: query, chosen: row.id == highlighted) {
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

    private func dismissTransient() -> Bool {
        if slashForm != nil { closeForm(); return true }
        if picking { mentionDismissed = true; return true }
        guard chat.replyTarget != nil else { return false }
        chat.replyTarget = nil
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

    /// With nothing to send, the end button is Stop whenever Rick works or speaks.
    private var trailing: some View {
        let action = EndAction(stoppable: stoppable, canSend: chat.canSend, hasVoice: voice != nil)
        return button(symbol: action.symbol, label: action.label,
                      help: action.help,
                      tint: action == .send && chat.canSend ? .rickAccent : nil, enabled: action != .send || chat.canSend, side: -1) {
            switch action {
            case .stop: onStop()
            case .dictate: pushToTalk?.startByClick()
            case .send: if chat.canSend { send() }
            }
        }
    }

    /// `side` is the pill's direction from the button. A button rests at the composer's end and buds out of the pill, merging into its middle.
    private func button(symbol: String, label: LocalizedStringKey, help: LocalizedStringKey?, tint: Color? = nil, enabled: Bool = true,
                        side: CGFloat, action: @escaping () -> Void) -> some View {
        let rest = layout.buttons
        let away = rest || reduceMotion
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.rickInputGlyph)
                .contentTransition(.symbolEffect(.replace))
                .rickAnimation(.snap, value: symbol)
                .foregroundStyle(Color.rickTextPrimary.opacity(enabled ? 1 : RickOpacity.disabled))
                .opacity(rest ? 1 : 0)
                .frame(width: NotchMetrics.composerButton, height: NotchMetrics.composerButton)
                .rickGlass(Circle(), tint: tint?.opacity(rest ? 1 : 0), interactive: true)
                .contentShape(Circle())
                .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .disabled(!enabled || !rest || state != .composer)
        .allowsHitTesting(rest)
        .rickLiquidScale(away ? 1 : 0.01)
        .offset(x: away ? 0 : side * (span - NotchMetrics.composerButton) / 2)
        .covered(covered || reduceMotion && !rest)
        .help(help ?? label)
        .accessibilityLabel(label)
        .accessibilityAction(.default) { action() }
        // A button resting inside the pill, or still moving out of it, shares its frame with the other one.
        .accessibilityHidden(true, isEnabled: !rest || morphing)
    }

    private func send() {
        if chat.phase == .responding { chat.queueDraft() } else { chat.send() }
        focus()
    }

    private func moveHighlight(_ step: Int) -> Bool {
        let rows = pickerRows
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
        if let command = SlashCommand.command(for: row) { open(command); return }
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
        case .commands: break
        case .attachments, .people, .photos, .windows:
            let (item, draft, seams) = (row.item, chat.draftID, mentionSeams)
            let (vision, characters) = (chat.core.supportsImages, MentionCategories.characters(contextTokens: chat.core.contextSize))
            Task {
                let payload = await MentionCategories.payload(for: item, seams: seams, vision: vision, characters: characters)
                guard chat.draftID == draft else { return }
                var chips: [ComposerSegment] = []
                if chat.phase == .idle { chips = payload.attachments.flatMap { [.attachment($0), .text(" ")] } }
                if let kind = item.group.mentionKind, !payload.text.isEmpty { chips += [.mention(Mention(kind: kind, name: item.title, text: payload.text)), .text(" ")] }
                insert(chips, at: anchor)
            }
        }
        focus()
    }

    /// A command takes the typed word with it and opens what it names under the field, or, for the two that write in the app the person was using, closes the notch and gets on with it. `/explain` sends its message at once.
    /// Another command is another case here.
    private func open(_ command: SlashCommand) {
        chat.draft = []
        highlighted = nil
        inputFocused = false
        switch command {
        case .routine: slashForm = RoutineSlashForm()
        case .reply: host?.close(); chat.core.writing?.reply()
        case .proofread: host?.close(); chat.core.writing?.proofread()
        case .explain: chat.explainScreen()
        default: break
        }
    }

    /// SwiftUI still reads the form once after it closes, while the sheet animates out; that read gets a blank form instead of unwrapping nil.
    private var formBinding: Binding<RoutineSlashForm> {
        Binding(get: { slashForm ?? RoutineSlashForm() }, set: { if slashForm != nil { slashForm = $0 } })
    }

    private func createRoutine() {
        guard let form = slashForm, form.canCreate, !creating else { return }
        creating = true
        Task {
            if await chat.runDirect(form.action(), line: form.line) { closeForm() }
            creating = false
        }
    }

    private func closeForm() {
        slashForm = nil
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

    /// After the field's resign has reached `inputFocused`, which it does on a task of its own.
    private func refocus() { Task { focus() } }
}

// MARK: - Detach

/// Where the drop is, from one progress value that a spring carries: 0 is the pill tucked behind the notch's bottom edge, 1 is at rest, and the spring's overshoot is the pill's.
/// The strand and the black turning to glass are functions of the same value, so an interruption continues from where it is and the close is the same poses backwards.
nonisolated struct DropPose {
    let progress: Double
    /// How far the tucked pill's bottom edge sits behind the notch's bottom edge.
    static let tuck: CGFloat = 16
    /// The progress where the strand has thinned to nothing and the pill is on its own, about 45% of the way through the spring's time, and where the black has fully turned to glass.
    static let snapped = 0.7, landed = 0.95

    private func ramp(_ from: Double, _ to: Double) -> Double {
        let t = min(max((progress - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private var travel: CGFloat { CGFloat(progress) }

    /// The pill's top edge below the notch's bottom edge. At rest it is `dropGap`; the host places the pill there and the view applies only the difference.
    func top(height: CGFloat) -> CGFloat { -(height + Self.tuck) + travel * (height + Self.tuck + NotchMetrics.dropGap) }

    /// The pill's top edge below the notch's bottom edge as drawn, negative while it is still inside the notch.
    func edge(rest: CGSize, notch: CGFloat) -> CGFloat { top(height: rest.height) + (rest.height - size(rest: rest, notch: notch).height) / 2 }

    /// 1 while the pill's top is inside the notch, thinning as the gap between them opens and 0 once it reaches `gooReach`: the strand that stretches between them and lets go.
    func strand(rest: CGSize, notch: CGFloat) -> CGFloat {
        pow(1 - min(max(edge(rest: rest, notch: notch) / RickMotion.Dictation.gooReach, 0), 1), 1.5)
    }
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

    /// The pill's size: `emerge` of its rest height and narrower than the notch while it is tucked inside it, growing to its full size as it falls clear, and stretched or squashed.
    /// Glass inside a container ignores a scale effect, so the glass outline and the black both draw this size instead.
    func size(rest: CGSize, notch: CGFloat) -> CGSize {
        let start = min(rest.width, RickMotion.Dictation.emerge * notch)
        let stretch = scale(height: rest.height)
        let grown = RickMotion.Dictation.emerge + (1 - RickMotion.Dictation.emerge) * CGFloat(ramp(0, Self.snapped))
        return CGSize(width: (start + (rest.width - start) * CGFloat(ramp(0.45, 0.85))) * stretch.x, height: rest.height * grown * stretch.y)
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

/// Offsets the pill by a `DropPose`, recomputed on every frame of the progress animation.
nonisolated struct DropFollow: ViewModifier, Animatable {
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
            content.visualEffect { view, proxy in view.offset(y: pose.top(height: proxy.size.height) - NotchMetrics.dropGap) }
        }
    }
}

/// The pill's content coming in behind the drop's shape and leaving ahead of it: opacity and blur from one value; opacity alone under Reduce Motion, which has no spring to carry it.
nonisolated struct DropContent: ViewModifier, Animatable {
    var progress: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let shown = min(max(progress, 0), 1)
        if reduceMotion {
            content.opacity(shown).animation(.easeOut(duration: RickMotion.Dictation.fade), value: shown)
        } else {
            content.opacity(shown).blur(radius: RickMotion.Pill.blur * (1 - shown))
        }
    }
}

/// The black the pill is made of while it is still the notch's, drawn over the glass at the same rect: the notch's bottom edge, a strand that stretches between it and the pill, and the pill's
/// fused mass, as one layer blurred and cut at a threshold so they flow together like liquid, thin and let go by themselves as the pill clears the notch, and meet and merge on the way home.
/// It is opaque black on a clear canvas, so it reads over any wallpaper, and the notch it hangs from is the real one. The crisp pill drawn on top keeps the exact outline the glass has while the
/// black fades to glass. Only shapes pass through the filter, never the pill's content, and the canvas exists only while there is black to draw.
nonisolated struct DropGoo: View, Animatable {
    var progress: Double
    let notch: CGSize
    let pill: CGSize
    var radius = NotchMetrics.composerRadius

    private static let blur = RickMotion.Dictation.gooBlur
    /// The canvas reaches this far past the shapes, where a blurred shape has faded below the threshold's half.
    private static let margin = 2 * blur

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    /// Straight where it leaves the notch, then flaring into the pill's top, so the blur rounds the join into a curve instead of a corner.
    private static func strand(thick: CGFloat, from top: CGFloat, to pillTop: CGFloat, pillWidth: CGFloat) -> Path {
        let flare = min(thick * 1.8, pillWidth) / 2
        var path = Path()
        path.move(to: CGPoint(x: -thick / 2, y: top))
        path.addLine(to: CGPoint(x: thick / 2, y: top))
        path.addQuadCurve(to: CGPoint(x: flare, y: pillTop + blur / 2), control: CGPoint(x: thick / 2, y: pillTop))
        path.addLine(to: CGPoint(x: -flare, y: pillTop + blur / 2))
        path.addQuadCurve(to: CGPoint(x: -thick / 2, y: top), control: CGPoint(x: -thick / 2, y: pillTop))
        path.closeSubpath()
        return path
    }

    var body: some View {
        let pose = DropPose(progress: progress)
        let above = notch.height + NotchMetrics.dropGap + Self.margin
        if pose.black > 0, pill.width > 0 {
            Canvas { context, canvas in
                context.translateBy(x: canvas.width / 2, y: above)
                let size = pose.size(rest: pill, notch: notch.width)
                let top = pose.top(height: pill.height) - NotchMetrics.dropGap + (pill.height - size.height) / 2
                let outline = { (width: CGFloat, height: CGFloat) in
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .path(in: CGRect(x: -width / 2, y: top, width: width, height: height))
                }
                let edge = -NotchMetrics.dropGap
                let (topCorner, bottomCorner) = NotchMetrics.cornerClosed

                // Filters on the context cut the layer as a whole; added inside it they would cut each shape alone.
                // At either end of the drop nothing is fusing, so the shapes draw as they are and no layer is blurred.
                var liquid = context
                if progress > 0, progress < 1 {
                    liquid.addFilter(.alphaThreshold(min: 0.5, color: .rickNotch))
                    liquid.addFilter(.blur(radius: Self.blur))
                }
                let fuse = { (goo: inout GraphicsContext) in
                    goo.fill(NotchShape(topCornerRadius: topCorner, bottomCornerRadius: bottomCorner)
                        .path(in: CGRect(x: -notch.width / 2, y: edge - notch.height, width: notch.width, height: notch.height)), with: .color(.rickNotch))
                    let held = pose.strand(rest: pill, notch: notch.width)
                    let thick = RickMotion.Dictation.gooStrand * held
                    if thick > 0 {
                        goo.fill(Self.strand(thick: thick, from: edge - Self.blur, to: top, pillWidth: size.width), with: .color(.rickNotch))
                        // As the gap opens the pill's fused mass pinches to the strand and hangs from the top edge, so the join thins instead of showing a wide web.
                        let pinch = min(size.width, RickMotion.Dictation.gooPinch * notch.width)
                        goo.fill(outline(pinch + (size.width - pinch) * held, size.height * held), with: .color(.rickNotch))
                    }
                }
                if progress > 0, progress < 1 { liquid.drawLayer(content: fuse) } else { fuse(&liquid) }
                // The fused mass under the pill would show through the glass as the black fades, so once the black fades the pill's own rect is cleared and refilled at the black's opacity.
                let pillPath = outline(size.width, size.height)
                if pose.black < 1 {
                    var clear = context
                    clear.blendMode = .destinationOut
                    clear.fill(pillPath, with: .color(.black))
                }
                context.fill(pillPath, with: .color(.rickNotch.opacity(pose.black)))
            }
            .frame(width: max(pill.width, notch.width) + 2 * Self.margin, height: above + pill.height * 1.3 + Self.margin)
            .offset(y: -above)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// How much of a held reply's reading time is left, as a hairline along the pill's bottom edge that drains toward its start. Nothing under Reduce Motion or while nothing counts down.
/// It reads the countdown itself, so the pill around it is not redrawn by every tick.
private struct DwellHairline: View {
    let source: ClosedPill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let drain = source.drain, !reduceMotion {
            Rectangle()
                .fill(Color.rickTextTertiary)
                .frame(height: RickSize.hairline)
                .scaleEffect(x: drain, anchor: .leading)
                .animation(.linear(duration: source.drainStep), value: drain)
                .accessibilityHidden(true)
        }
    }
}

/// Drives the drop. The shape's progress and the content have their own springs on their own clocks, so one retargets from where it is without jumping.
/// The pill mounts tucked at 0 and the view calls `arrive()` once it is in the tree, which sends it out, so a pill that appears already at its target still animates.
@MainActor @Observable
final class ComposerDetach {
    private(set) var progress = 0.0
    /// How much of the content has come in: 1 once it has, starting behind the shape.
    private(set) var content = 0.0
    /// The closed notch is swelling as the pill starts out of it.
    private(set) var budding = false
    /// The direction: out of the notch or home.
    private(set) var showing = false
    /// In the view tree: from the press until the retract has finished.
    private(set) var visible = false
    @ObservationIgnored private var walk: Task<Void, Never>?
    @ObservationIgnored private var reduceMotion = false
    /// Mounted at 0 and waiting for the view to arrive.
    @ObservationIgnored private var tucked = false

    func go(_ show: Bool, reduceMotion: Bool) {
        showing = show
        self.reduceMotion = reduceMotion
        walk?.cancel()
        guard show else { return retract() }
        if visible && !tucked { emerge() } else { (visible, tucked) = (true, true) }
    }

    /// The pill is in the view tree at 0: out it goes.
    func arrive() {
        guard tucked else { return }
        tucked = false
        if showing { emerge() }
    }

    private func emerge() {
        let leaving = progress < 1
        withAnimation(RickMotion.animation(.budOut, reduceMotion: reduceMotion)) { progress = 1 }
        withAnimation(RickMotion.animation(.reveal, reduceMotion: reduceMotion)) { content = 1 }
        // A pill that is already out, such as one riding from the open panel, does not swell the notch.
        guard leaving, !reduceMotion else { return }
        withAnimation(RickMotion.Dictation.budAnimation) { budding = true }
        walk = Task {
            try? await Task.sleep(for: .seconds(RickMotion.Dictation.budHold))
            if !Task.isCancelled { withAnimation(RickMotion.Dictation.budAnimation) { budding = false } }
        }
    }

    /// The content leaves first; then the pill melts home, which never bounces through the notch.
    private func retract() {
        tucked = false
        withAnimation(RickMotion.Dictation.leaveAnimation) { (content, budding) = (0, false) }
        walk = Task {
            try? await Task.sleep(for: .seconds(reduceMotion ? RickMotion.Dictation.fade : RickMotion.Dictation.leave))
            guard !Task.isCancelled else { return }
            withAnimation(RickMotion.animation(.budHome, reduceMotion: reduceMotion)) { progress = 0 }
            try? await Task.sleep(for: .seconds(reduceMotion ? RickMotion.Dictation.fade : RickMotion.Dictation.retract))
            if !Task.isCancelled { visible = false }
        }
    }

    /// Out at rest at once, for a pill that leaves the open panel's slot and must not go behind the notch first.
    func rest() {
        walk?.cancel()
        tucked = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { (showing, visible, progress, content, budding) = (true, true, 1, 1, false) }
    }

    /// Gone at once, for when the open panel takes the composer's place.
    func reset() {
        walk?.cancel()
        tucked = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { (showing, visible, progress, content, budding) = (false, false, 0, 0, false) }
    }
}

/// What the composer's end button does, which is the one source of its glyph and its spoken name.
enum EndAction: Equatable {
    case stop, dictate, send

    init(stoppable: Bool, canSend: Bool, hasVoice: Bool) {
        self = stoppable && !canSend ? .stop : !canSend && hasVoice ? .dictate : .send
    }

    var symbol: String {
        switch self {
        case .stop: "stop.fill"
        case .dictate: "mic.fill"
        case .send: "arrow.up"
        }
    }

    var label: LocalizedStringKey {
        switch self {
        case .stop: "Stop"
        case .dictate: "Talk"
        case .send: "Send message"
        }
    }

    var help: LocalizedStringKey {
        switch self {
        case .stop: "Stop (Esc)"
        case .dictate: "Click to talk, click Stop to send"
        case .send: label
        }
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

/// Which pill floats under a closed notch, and what it holds for a moment when a reply finishes there: its text, or a note that it is ready to read, or Done.
/// A held reply counts down a reading time that follows the reader: it waits while the pointer is over the notch or the pill, and runs slower while the person is busy elsewhere.
@MainActor @Observable
final class ClosedPill {
    /// What should float now, or nil.
    private(set) var target: PillState?
    /// The newest target, which the pill keeps showing while it retracts.
    private(set) var shown = PillState.thinking
    /// How much of a held reply's reading time is left, 1 down to 0. Nil when nothing counts down.
    private(set) var drain: Double?
    /// How long the hairline takes to reach the `drain` just set: the countdown's step, so it moves steadily between wakes.
    private(set) var drainStep = ClosedPill.tick
    /// A held long reply has waited long enough to say how to read it.
    private(set) var hint = false
    /// The pointer is over the notch or the pill, which stops the countdown.
    @ObservationIgnored var pointerOver = false { didSet { napping?.cancel() } }
    @ObservationIgnored private var napping: Task<Void, Never>?
    @ObservationIgnored private var hold: Task<Void, Never>?
    @ObservationIgnored private var replying = false
    @ObservationIgnored private let minimum: TimeInterval
    @ObservationIgnored private let userActive: () -> Bool
    @ObservationIgnored private let idleSince: () -> TimeInterval

    /// Time to notice the pill, plus about three words a second: a reader's pace with room to spare, a little under the voice's, so a glance never loses the end.
    static let noticeSeconds = 1.5
    static let secondsPerWord = 0.3
    /// A reply that has no text in the pill stays long enough to be noticed and hovered.
    static let readySeconds = 5.0
    /// A card in the pill is for acting on, so it stays longer than a line of words, and longer still while the pointer is on it.
    static let cardSeconds = 8.0
    static let hintDelay = 1.0
    /// The shortest any ended turn's pill stays; after it, a click or key elsewhere ends it.
    static let minimumSeconds = 2.0
    /// Done and Stopped at its limit have no text to read, so they wait this long when nobody interacts.
    static let idleSeconds = 5.0
    /// Someone using the mouse or keyboard in the last `activeWindow` seconds is busy elsewhere and takes this much longer to look up.
    static let busyStretch = 1.6
    nonisolated static let activeWindow = 3.0
    /// The countdown's longest step, which is also how often the person's activity is read: three cheap system queries.
    /// The pointer wakes it at once, and the hint, the end and the drain are timed to the instant, so only the idle exit and the busy stretch lag, by under a step.
    static let tick = 0.5

    init(minimum: TimeInterval = ClosedPill.minimumSeconds, userActive: @escaping () -> Bool = ClosedPill.systemActive, idleSince: @escaping () -> TimeInterval = ClosedPill.systemIdleSince) {
        self.minimum = minimum
        self.userActive = userActive
        self.idleSince = idleSince
    }

    /// Seconds since the person last clicked or pressed a key anywhere, which needs no permission. Moving the mouse alone does not count.
    nonisolated static func systemIdleSince() -> TimeInterval {
        [CGEventType.leftMouseDown, .rightMouseDown, .keyDown].map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
    }

    /// Whether the person touched the mouse, a scroll or a key recently, which needs no permission.
    nonisolated static func systemActive() -> Bool {
        [CGEventType.mouseMoved, .scrollWheel, .keyDown].contains { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < activeWindow }
    }

    /// How long a held reply stays, before the reader's pace stretches it; nil for a state with no text to read.
    static func dwell(_ state: PillState) -> TimeInterval? {
        switch state {
        case .reply(let text): noticeSeconds + secondsPerWord * Double(WordPacer.wordCount(PillReply.plain(text)))
        case .replyReady, .cardReady: readySeconds
        case .card: cardSeconds
        default: nil
        }
    }

    /// The state a closed notch floats for these facts: voice only on its own display, the rest on every other display unless a panel is open elsewhere.
    /// A compact handle floats it too: its window grows to the canvas while the pill is out (`NotchViewModel.pillOut`).
    static func floating(_ pill: PillState, closed: Bool, voiceHere: Bool, otherOpen: Bool) -> PillState? {
        closed && pill.floatsWhenClosed && (voiceHere || !otherOpen) ? pill : nil
    }

    /// A reply that ends cleanly while its pill floats becomes what `answer` says (Done without one) and a reply that stopped at its limit becomes Stopped at its limit; each holds, then goes.
    /// A reply that was said aloud and is too long for the pill goes at once. Anything else that takes the pill away lets it go at once, and anything new replaces either.
    func follow(_ floating: PillState?, finishedCleanly: Bool, atLimit: Bool = false, atBudget: Bool = false, answer: @autoclosure () -> PillState? = nil) {
        hold?.cancel()
        (drain, hint) = (nil, false)
        let wasReplying = replying
        replying = floating != nil && (wasReplying || floating?.isRunning == true)
        let said = target?.isRunning != true
        let ended = floating == nil && (finishedCleanly || atLimit) && (target?.isRunning == true || wasReplying && (target == .speaking || target?.isAnswer == true))
        target = floating
        if ended {
            let held = atLimit ? (atBudget ? PillState.budget : .limited) : answer() ?? .done
            target = said && held.isChip ? nil : held
        }
        if let target { shown = target }
        guard ended, let target else { return }
        hold = Task { await countdown(for: target) }
    }

    /// A sleep the pointer can cut short, so a pause or resume lands when the pointer does.
    private func nap(_ seconds: Double) async {
        let nap = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
        napping = nap
        await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
    }

    private func countdown(for state: PillState) async {
        let reading = Self.dwell(state)
        let total = max(reading ?? Self.idleSeconds, minimum)
        let clock = ContinuousClock()
        var left = total, waited = 0.0, last = clock.now
        if reading != nil {
            (drainStep, drain) = (ClosedPill.tick, 1)
            try? await Task.sleep(for: .milliseconds(16))
        }
        while left > 0 {
            let paused = pointerOver
            let stretch = !paused && userActive() ? Self.busyStretch : 1
            // Paused, only the hint is due; the pointer's return cuts the sleep short.
            var step = paused ? 60 : min(Self.tick, left * stretch)
            if state.isChip, !hint { step = min(step, max(Self.hintDelay - waited, 0)) }
            if reading != nil, !paused { (drainStep, drain) = (step, max((left - step / stretch) / total, 0)) }
            await nap(step)
            guard !Task.isCancelled else { return }
            let elapsed = last.duration(to: clock.now) / .seconds(1)
            last = clock.now
            waited += elapsed
            if state.isChip, waited >= Self.hintDelay, !hint { hint = true }
            guard !paused else { continue }
            if waited >= minimum, idleSince() < waited - minimum { break }
            left -= elapsed / stretch
            if reading != nil { drain = max(left / total, 0) }
        }
        (target, drain) = (nil, nil)
    }
}

private extension View {
    /// Leaves the glass group and fades out while the attach sheet covers the row. The text keeps its layout, so nothing shifts.
    func covered(_ covered: Bool) -> some View {
        rickGlassHidden(covered).allowsHitTesting(!covered)
    }
}

/// The `@` token and `/` word the draft holds. Each is parsed when its input changes, and every reader in the same pass shares that parse.
@MainActor
final class ComposerTriggers {
    private var context: String?
    private var token: MentionTrigger?
    private var draft: [ComposerSegment]?
    private var word: SlashTrigger?
    /// How many parses ran, for the tests.
    private(set) var parses = 0

    func mention(in context: String) -> MentionTrigger? {
        if context != self.context { (self.context, token) = (context, MentionTrigger.parse(context)); parses += 1 }
        return token
    }

    func slash(in draft: [ComposerSegment]) -> SlashTrigger? {
        if draft != self.draft { (self.draft, word) = (draft, SlashTrigger.parse(draft)); parses += 1 }
        return word
    }
}
