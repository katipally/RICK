import AppKit
import RCore
import os
import SwiftUI

/// What the one pill shows. It is chosen in `resolve`, except `done` and the finished-reply states (`reply`, `replyReady`) once speech is over, which only a closed notch holds (see `ClosedPill`); text such as the tool label or the notice is read live by the content.
enum PillState: Equatable {
    case hidden, composer
    /// `stop` is the click-started session's button; a held key ends the session itself.
    case listening(stop: Bool)
    case preparing, notice
    case thinking, working, replying
    /// Rick is saying a reply or an announcement aloud: over the running reply wherever it shows, and on its own under a closed notch.
    case speaking
    /// Scrolled up in the reply; `stop` while the reply still runs.
    case latest(stop: Bool)
    case approval, failure
    /// An outward action the person already allowed is about to run: the seconds left and Cancel. See `CancelWindow`.
    case countdown
    /// A short reply, shown whole in the closed pill: word by word with the voice, or fading in when nothing is said. See `PillReply`.
    case reply(String)
    /// A longer reply waits in the panel; the closed pill says so, and the notch opens on hover.
    case replyReady
    /// A small card, such as a change with its Undo, shown and tappable in the closed pill. `id` is the card's; the pill reads the card from the chat. See `PillReply`.
    case card(String)
    /// A card too big for the pill waits in the panel; the closed pill is a chip that opens Chat.
    case cardReady
    /// A background task is waiting on an answer.
    case question
    /// The person's own mouse or keyboard stopped Rick while it used the real input: Resume and Stop.
    case paused
    /// An iPhone holds control of this Mac: Take back.
    case remote
    /// The reply finished while the notch stayed closed.
    case done
    /// A background task finished while the notch stayed closed.
    case taskDone
    /// The reply stopped at its limit while the notch stayed closed. Neutral: the answer is there, maybe unfinished.
    case limited
    /// The reply stopped at a token limit in Settings > Usage while the notch stayed closed: Continue lets it go on.
    case budget
    /// The selected model needs the network and there is none, while the notch stays closed. It goes when the network returns.
    case offline
    /// A grant a feature in use lacks, with a button to its System Settings pane, while the notch stays closed. It goes when the grant returns.
    case access(AccessNeeded)
    /// A run that used the computer ended with the model saying it could not finish, and why when it said. Neutral like `limited`: the reply says the rest, and there is nothing to retry.
    case couldNot(String?)
    /// A call was found: "Record 'Standup'?" with Record and Not now.
    case meetingPrompt
    /// A meeting is recording, or being written up after it, while the notch stayed closed.
    case meetingRecording, meetingProcessing
    /// Rick has a suggestion: the compact pill, and the card it opens when tapped.
    case suggestion, suggestionCard

    /// A card that spans the composer's width, not a label.
    var isCard: Bool {
        switch self {
        case .approval, .question, .suggestionCard, .card: true
        default: false
        }
    }

    var isVoice: Bool {
        switch self {
        case .listening, .preparing, .notice: true
        default: false
        }
    }

    /// A reply the closed pill holds once the run is over.
    var isAnswer: Bool {
        switch self {
        case .reply, .replyReady, .card, .cardReady: true
        default: false
        }
    }

    /// A chip that says an answer waits in the panel.
    var isChip: Bool { self == .replyReady || self == .cardReady }

    /// A closed notch floats what the user watches or answers; the composer and the browsing states belong to the open panel.
    var floatsWhenClosed: Bool {
        switch self {
        case .hidden, .composer, .latest: false
        default: true
        }
    }

    /// A reply in progress, whose clean end is worth a Done.
    var isRunning: Bool { self == .thinking || self == .working || self == .replying }

    /// What the pill shows and VoiceOver says for a state. `detail` is the live text of the states that carry one: the running tool, the speech model's progress, the notice, the reply's newest line.
    /// Without it they fall back to a name that stays the same while the detail changes, so it also tells whether a new state began. Nil where the state's own controls speak.
    func spoken(detail: String? = nil) -> String? {
        switch self {
        case .hidden, .composer, .approval, .countdown, .question, .meetingPrompt, .latest, .suggestionCard, .card: nil
        case .paused: String(localized: "Paused, you took over", comment: "Pill: Rick stopped because the person moved the mouse or pressed a key while it was using them")
        case .remote: String(localized: "iPhone is driving", comment: "Pill: an iPhone has taken control of this Mac")
        case .suggestion: detail ?? String(localized: "Rick has a suggestion", comment: "Pill: Rick offers something unprompted")
        case .meetingRecording: String(localized: "Recording a meeting", comment: "Pill: a meeting is being recorded")
        case .meetingProcessing: String(localized: "Writing up your meeting", comment: "Pill: a recorded meeting is being transcribed and summarized")
        case .listening: String(localized: "Listening", comment: "Pill: dictation is listening")
        case .preparing: detail ?? String(localized: "Getting ready…")
        case .notice: detail ?? String(localized: "Notice")
        case .thinking: WorkingStatus.thinking.title
        case .working: detail ?? String(localized: "Working")
        case .replying: WorkingStatus.replying.title
        case .speaking: detail ?? String(localized: "Speaking", comment: "Pill: Rick is reading a reply aloud")
        case .failure: detail.map { String(localized: "Couldn’t finish: \($0)") } ?? String(localized: "Couldn’t finish")
        case .done: String(localized: "run.done", defaultValue: "Done", comment: "Status of a run that finished")
        case .reply(let text): PillReply.plain(text)
        case .replyReady: String(localized: "Reply ready", comment: "Pill: a longer reply is waiting in the notch")
        case .cardReady: String(localized: "Open chat", comment: "Pill: a card too big for the pill waits in the chat; a tap opens it")
        case .taskDone: detail ?? String(localized: "Task done")
        case .limited: String(localized: "Stopped at its limit", comment: "Status of a run that used up its budget")
        case .budget: String(localized: "Budget reached", comment: "Pill: the reply stopped at a token limit set in Settings > Usage")
        case .offline: String(localized: "Offline", comment: "Pill: the selected model needs the internet and this Mac has no connection")
        case .access(let need): need.title
        case .couldNot(let reason): reason.map { String(localized: "Couldn’t finish: \($0)") } ?? String(localized: "Couldn’t finish")
        }
    }

    /// The first sentence of an error, short enough for a pill; nil when there is none to say.
    static func failureCause(_ error: String?, limit: Int = 60) -> String? {
        guard let line = error?.split(whereSeparator: \.isNewline).first else { return nil }
        let sentence = line.split(separator: ". ", maxSplits: 1).first.map(String.init)?.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "."))) ?? ""
        guard !sentence.isEmpty else { return nil }
        return sentence.count > limit ? sentence.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…" : sentence
    }

    struct Inputs {
        var voice = VoiceController.Phase.idle
        var clickDictation = false
        var approval = false
        /// An allowed outward action waits out its cancel window.
        var countdown = false
        /// A background task is asking the person something.
        var question = false
        /// The person's own hands stopped the chat turn; see `ChatStore.handHeld`.
        var paused = false
        /// An iPhone holds control of this Mac.
        var remote = false
        /// A background task finished unseen. Only a closed notch says so, so the open panel passes false.
        var taskDone = false
        var tab = NotchViewModel.Tab.chats
        var scrolledUp = false
        var status: WorkingStatus?
        var responding = false
        /// The run ended without an answer. Only a closed notch says so, so the open panel passes false and keeps its composer; the transcript and the error banner carry Retry there.
        var failed = false
        /// Rick is speaking aloud.
        var speaking = false
        /// The panel is open: it keeps its composer while Rick speaks and no run is going.
        var open = false
        /// What Rick is saying aloud is a finished reply short enough for the pill (see `PillReply`): its text. Only a closed notch asks.
        var glance: String?
        /// What Meetings asks of the pill; see `MeetingController.pill(closed:)`.
        var meeting: Meeting?
        /// What the nudge engine asks of the pill; nil when nothing is waiting.
        var suggestion: Offer?
        /// The selected model needs the network and there is none. Only a closed notch says so; the open panel has its banner.
        var offline = false
        /// A grant the talk key or the latest reply needed and does not have. Only a closed notch says so; Settings and the reply note say it in the panel.
        var access: AccessNeeded?
    }

    enum Meeting { case prompt, recording, processing }
    /// The compact pill, or the open card. A card shows only while the panel is open on Chat.
    enum Offer { case compact, card }

    /// Voice wins over everything, then a waiting approval, then a cancel countdown, then a task's question, then an offer to record, then a run the person paused, then browsing up, then the running reply; a suggestion only takes the pill that would otherwise be the composer. Speech takes over from Thinking, Replying and a step that has ended, not from a running tool.
    /// A short reply that is being spoken takes its text into the pill; on the Chats tab a past chat offers to be continued, and every other tab has no pill.
    static func resolve(_ input: Inputs) -> PillState {
        switch input.voice {
        case .preparing: return .preparing
        case .listening: return .listening(stop: input.clickDictation)
        case .finishing: return .listening(stop: false)
        case .notice: return .notice
        case .idle: break
        }
        if input.approval { return .approval }
        if input.countdown { return .countdown }
        if input.question { return .question }
        if input.remote { return .remote }
        if input.meeting == .prompt { return .meetingPrompt }
        let busy = input.responding || input.status != nil
        if input.paused, busy { return .paused }
        if input.tab == .chats, input.scrolledUp { return .latest(stop: input.responding) }
        if busy {
            if input.speaking, input.status?.yieldsToSpeech ?? true { return .speaking }
            switch input.status {
            case .none, WorkingStatus.thinking?: return .thinking
            case WorkingStatus.replying?: return .replying
            default: return .working
            }
        }
        switch input.tab {
        case .chats:
            if input.failed { return .failure }
            if input.taskDone { return .taskDone }
            if input.speaking, !input.open { return input.glance.map(PillState.reply) ?? .speaking }
            if input.meeting == .recording { return .meetingRecording }
            if input.meeting == .processing { return .meetingProcessing }
            if input.offline { return .offline }
            if let access = input.access { return .access(access) }
            return input.suggestion.map { $0 == .card ? PillState.suggestionCard : .suggestion } ?? .composer
        case .routines, .connections, .settings: return .hidden
        }
    }
}

/// How big the pill is for a state. The composer is the widest it can be; every other state hugs what it shows, up to the composer's width.
/// Every one-line state is `lineHeight` tall, so only the width changes between them; a card is as tall as its content.
enum PillFit {
    /// The composer button's size, which every one-line pill shares.
    static let lineHeight = NotchMetrics.composerButton

    /// What a one-line label has of a pill `maxWidth` wide: the mark and its cap on one side and Stop or the other cap on the other take about a line height each.
    static func textWidth(maxWidth: CGFloat) -> CGFloat { max(0, maxWidth - 2 * lineHeight) }

    /// The composer's total width: the open panel's body, whose top corners flare out by `cornerOpen.top` on each side, so its outer edges meet the body's.
    static func maxWidth(layoutWidth: CGFloat) -> CGFloat {
        max(NotchMetrics.composerButton, layoutWidth - 2 * NotchMetrics.cornerOpen.top)
    }

    /// `ideal` is the measured size of the state's content, `fieldHeight` the text field's, `maxHeight` what the canvas leaves for a card.
    static func size(_ state: PillState, ideal: CGSize, fieldHeight: CGFloat, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let least = lineHeight
        switch state {
        case .composer:
            return CGSize(width: NotchComposer.pillWidth(in: maxWidth), height: max(NotchMetrics.composerButton, fieldHeight))
        case .approval, .question, .suggestionCard, .card:
            return CGSize(width: max(least, maxWidth), height: min(max(least, ideal.height), max(least, maxHeight)))
        default:
            return CGSize(width: min(max(least, ideal.width), max(least, maxWidth)), height: max(least, ideal.height))
        }
    }
}

/// Which finished replies the closed pill shows whole. A reply is short when it is one run of plain text, with no card, picture, code, list, table or heading,
/// that fits `glanceLines` lines of what the pill's width leaves for text; the pill shows it in one rolling line. Any other reply with text is `replyReady`.
/// A reply whose one card is compact (`WidgetTree.isCompact`, measured from the card itself) and whose words, if any, are short shows that card in the pill, tappable; any other card waits behind the `cardReady` chip.
enum PillReply {
    static let glanceLines = 2
    /// No glyph of the pill's font averages narrower than this many ems, which bounds what could fit before anything is measured.
    private static let leastAdvance: CGFloat = 0.35

    /// What a finished reply holds the closed pill in, or nil when it has no text and no card.
    static func state(for reply: Reply, maxWidth: CGFloat) -> PillState? {
        let texts = reply.parts.compactMap { part -> String? in
            if case .text(let text) = part, !text.isEmpty { text } else { nil }
        }
        let cards = reply.parts.compactMap { part -> WidgetCard? in
            if case .widget(let card) = part { card } else { nil }
        }
        let pictures = reply.parts.contains { if case .image = $0 { true } else { false } }
        if let card = cards.first, cards.count == 1, card.tree.isCompact, !pictures, texts.count <= 1, texts.allSatisfy({ fits($0, width: PillFit.textWidth(maxWidth: maxWidth)) }) { return .card(card.id) }
        guard let text = texts.first else { return cards.isEmpty ? nil : .cardReady }
        if !cards.isEmpty { return .cardReady }
        return texts.count == 1 && !pictures && fits(text, width: PillFit.textWidth(maxWidth: maxWidth)) ? PillState.reply(text) : PillState.replyReady
    }

    /// The text as the pill shows it: inline markup read, line breaks as spaces.
    static func plain(_ text: String) -> String {
        let read = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))).map { String($0.characters) } ?? text
        return read.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    private struct Fit: Equatable {
        let text: String
        let width: CGFloat
        let pointSize: CGFloat
        let fits: Bool
    }
    /// The last answer. The pill is asked about the same reply on every redraw, and a reply that is still the same is not measured again.
    private static let lastFit = OSAllocatedUnfairLock<Fit?>(initialState: nil)

    /// O(text) for text under the bound, O(1) above it, and O(1) again for the text last asked about.
    private static func fits(_ text: String, width: CGFloat) -> Bool {
        let pointSize = NSFont.preferredFont(forTextStyle: .title2).pointSize
        if let last = lastFit.withLock({ $0 }), last.text == text, last.width == width, last.pointSize == pointSize { return last.fits }
        let result = measuredFit(text, width: width)
        lastFit.withLock { $0 = Fit(text: text, width: width, pointSize: pointSize, fits: result) }
        return result
    }

    private static func measuredFit(_ text: String, width: CGFloat) -> Bool {
        let font = NSFont.preferredFont(forTextStyle: .title2)
        guard width > 0, text.utf16.count <= Int(CGFloat(glanceLines) * width / (font.pointSize * leastAdvance)), !hasBlocks(text) else { return false }
        let lineHeight = (font.ascender - font.descender + font.leading).rounded(.up)
        let box = (plain(text) as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin, attributes: [.font: font])
        return box.height <= CGFloat(glanceLines) * lineHeight + 1
    }

    private static func hasBlocks(_ text: String) -> Bool {
        text.contains("`") || text.contains("![") || text.split(separator: "\n").contains { line in
            let start = line.drop { $0 == " " || $0 == "\t" }
            if ["#", ">", "|"].contains(where: { start.hasPrefix($0) }) || ["- ", "* ", "+ "].contains(where: { start.hasPrefix($0) }) { return true }
            let rest = start.drop(while: \.isNumber)
            return rest.count < start.count && (rest.hasPrefix(". ") || rest.hasPrefix(") "))
        }
    }
}
