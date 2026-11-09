import SwiftUI

/// What the one pill shows. It is chosen in `resolve`, except `done`, which only a closed notch holds (see `ClosedPill`); text such as the tool label or the notice is read live by the content.
enum PillState: Equatable {
    case hidden, composer
    /// `stop` is the click-started session's button; a held key ends the session itself.
    case listening(stop: Bool)
    case preparing, notice
    case thinking, working, writing
    /// Rick is saying a reply or an announcement aloud while the notch is closed.
    case speaking
    /// Scrolled up in the reply; `stop` while the reply still runs.
    case latest(stop: Bool)
    case approval, failure, continueChat
    /// A background task is waiting on an answer.
    case question
    /// The person's own mouse or keyboard stopped Rick while it used the real input: Resume and Stop.
    case paused
    /// The reply finished while the notch stayed closed.
    case done
    /// A background task finished while the notch stayed closed.
    case taskDone
    /// The reply stopped at its limit while the notch stayed closed. Neutral: the answer is there, maybe unfinished.
    case limited
    /// A call was found: "Record 'Standup'?" with Record and Not now.
    case meetingPrompt
    /// A meeting is recording, or being written up after it, while the notch stayed closed.
    case meetingRecording, meetingProcessing
    /// Rick has a suggestion: the compact pill, and the card it opens when tapped.
    case suggestion, suggestionCard

    /// A card that spans the composer's width, not a label.
    var isCard: Bool { self == .approval || self == .question || self == .suggestionCard }

    var isVoice: Bool {
        switch self {
        case .listening, .preparing, .notice: true
        default: false
        }
    }

    /// A closed notch floats what the user watches or answers; the composer and the browsing states belong to the open panel.
    var floatsWhenClosed: Bool {
        switch self {
        case .hidden, .composer, .latest, .continueChat: false
        default: true
        }
    }

    /// A reply in progress, whose clean end is worth a Done.
    var isRunning: Bool { self == .thinking || self == .working || self == .writing }

    /// What the pill shows and VoiceOver says for a state. `detail` is the live text of the states that carry one: the running tool, the speech model's progress, the notice, the reply's newest line.
    /// Without it they fall back to a name that stays the same while the detail changes, so it also tells whether a new state began. Nil where the state's own controls speak.
    func spoken(detail: String? = nil) -> String? {
        switch self {
        case .hidden, .composer, .approval, .question, .meetingPrompt, .latest, .continueChat, .suggestionCard: nil
        case .paused: String(localized: "Paused, you took over", comment: "Pill: Rick stopped because the person moved the mouse or pressed a key while it was using them")
        case .suggestion: detail ?? String(localized: "Rick has a suggestion", comment: "Pill: Rick offers something unprompted")
        case .meetingRecording: String(localized: "Recording a meeting", comment: "Pill: a meeting is being recorded")
        case .meetingProcessing: String(localized: "Writing up your meeting", comment: "Pill: a recorded meeting is being transcribed and summarized")
        case .listening: String(localized: "Listening", comment: "Pill: dictation is listening")
        case .preparing: detail ?? String(localized: "Getting ready…")
        case .notice: detail ?? String(localized: "Notice")
        case .thinking: WorkingStatus.thinking.title
        case .working: detail ?? String(localized: "Working")
        case .writing: detail ?? WorkingStatus.writing.title
        case .speaking: detail ?? String(localized: "Speaking", comment: "Pill: Rick is reading a reply aloud")
        case .failure: String(localized: "Couldn’t finish")
        case .done: String(localized: "Done", comment: "Pill: the reply finished")
        case .taskDone: detail ?? String(localized: "Task done")
        case .limited: String(localized: "Stopped at its limit", comment: "Pill: the reply used up its budget")
        }
    }

    struct Inputs {
        var voice = VoiceController.Phase.idle
        var clickDictation = false
        var approval = false
        /// A background task is asking the person something.
        var question = false
        /// The person's own hands stopped the chat turn; see `ChatStore.handHeld`.
        var paused = false
        /// A background task finished unseen. Only a closed notch says so, so the open panel passes false.
        var taskDone = false
        var tab = NotchViewModel.Tab.home
        var scrolledUp = false
        var status: WorkingStatus?
        var responding = false
        /// The run ended without an answer. Only a closed notch says so, so the open panel passes false and keeps its composer; the transcript and the error banner carry Retry there.
        var failed = false
        var historyOpen = false
        /// Rick is speaking aloud. Only a closed notch says so, so the open panel passes false and keeps its composer.
        var speaking = false
        /// What Meetings asks of the pill; see `MeetingController.pill(closed:)`.
        var meeting: Meeting?
        /// What the nudge engine asks of the pill; nil when nothing is waiting.
        var suggestion: Offer?
    }

    enum Meeting { case prompt, recording, processing }
    /// The compact pill, or the open card. A card shows only while the panel is open on Chat.
    enum Offer { case compact, card }

    /// Voice wins over everything, then a waiting approval, then a task's question, then an offer to record, then a run the person paused, then browsing up, then the running reply; a suggestion only takes the pill that would otherwise be the composer. Speech takes over from Thinking and Writing, not from a running tool.
    static func resolve(_ input: Inputs) -> PillState {
        switch input.voice {
        case .preparing: return .preparing
        case .listening: return .listening(stop: input.clickDictation)
        case .finishing: return .listening(stop: false)
        case .notice: return .notice
        case .idle: break
        }
        if input.approval { return .approval }
        if input.question { return .question }
        if input.meeting == .prompt { return .meetingPrompt }
        let busy = input.responding || input.status != nil
        if input.paused, busy { return .paused }
        if input.tab == .home, input.scrolledUp { return .latest(stop: input.responding) }
        if busy {
            switch input.status {
            case .none, WorkingStatus.thinking?: return input.speaking ? .speaking : .thinking
            case WorkingStatus.writing?: return input.speaking ? .speaking : .writing
            default: return .working
            }
        }
        switch input.tab {
        case .home: return input.failed ? .failure : input.taskDone ? .taskDone : input.speaking ? .speaking : input.meeting == .recording ? .meetingRecording : input.meeting == .processing ? .meetingProcessing : input.suggestion.map { $0 == .card ? PillState.suggestionCard : .suggestion } ?? .composer
        case .history: return input.historyOpen ? .continueChat : .hidden
        case .settings, .timeTravel: return .hidden
        }
    }
}

/// How big the pill is for a state. The composer is the widest it can be; every other state hugs what it shows, up to the composer's width.
enum PillFit {
    /// The composer's total width: the open panel's body, whose top corners flare out by `cornerOpen.top` on each side, so its outer edges meet the body's.
    static func maxWidth(layoutWidth: CGFloat) -> CGFloat {
        max(NotchMetrics.composerButton, layoutWidth - 2 * NotchMetrics.cornerOpen.top)
    }

    /// `ideal` is the measured size of the state's content, `fieldHeight` the text field's, `maxHeight` what the canvas leaves for a card.
    static func size(_ state: PillState, ideal: CGSize, fieldHeight: CGFloat, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let least = NotchMetrics.pillHeight
        switch state {
        case .composer:
            return CGSize(width: NotchComposer.pillWidth(in: maxWidth), height: max(NotchMetrics.composerButton, fieldHeight))
        case .approval, .question, .suggestionCard:
            return CGSize(width: max(least, maxWidth), height: min(max(least, ideal.height), max(least, maxHeight)))
        default:
            return CGSize(width: min(max(least, ideal.width), max(least, maxWidth)), height: max(least, ideal.height))
        }
    }
}
