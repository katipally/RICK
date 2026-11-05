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
    /// The reply finished while the notch stayed closed.
    case done
    /// A background task finished while the notch stayed closed.
    case taskDone
    /// The reply stopped at its limit while the notch stayed closed. Neutral: the answer is there, maybe unfinished.
    case limited

    /// A card that spans the composer's width, not a label.
    var isCard: Bool { self == .approval || self == .question }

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

    /// What the pill shows and VoiceOver says for a state. `detail` is the live text of the states that carry one: the running tool, the speech model's progress, the notice.
    /// Without it they fall back to a name that stays the same while the detail changes, so it also tells whether a new state began. Nil where the state's own controls speak.
    func spoken(detail: String? = nil) -> String? {
        switch self {
        case .hidden, .composer, .approval, .question, .latest, .continueChat: nil
        case .listening: String(localized: "Listening", comment: "Pill: dictation is listening")
        case .preparing: detail ?? String(localized: "Getting ready…")
        case .notice: detail ?? String(localized: "Notice")
        case .thinking: WorkingStatus.thinking.title
        case .working: detail ?? String(localized: "Working")
        case .writing: WorkingStatus.writing.title
        case .speaking: String(localized: "Speaking", comment: "Pill: Rick is reading a reply aloud")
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
        /// A background task finished unseen. Only a closed notch says so, so the open panel passes false.
        var taskDone = false
        var tab = NotchViewModel.Tab.home
        var scrolledUp = false
        var status: WorkingStatus?
        var responding = false
        var failed = false
        var historyOpen = false
        /// Rick is speaking aloud. Only a closed notch says so, so the open panel passes false and keeps its composer.
        var speaking = false
    }

    /// Voice wins over everything, then a waiting approval, then a task's question, then browsing up, then the running reply. Speech takes over from Thinking and Writing, not from a running tool.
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
        let busy = input.responding || input.status != nil
        if input.tab == .home, input.scrolledUp { return .latest(stop: input.responding) }
        if busy {
            switch input.status {
            case .none, WorkingStatus.thinking?: return input.speaking ? .speaking : .thinking
            case WorkingStatus.writing?: return input.speaking ? .speaking : .writing
            default: return .working
            }
        }
        switch input.tab {
        case .home: return input.failed ? .failure : input.taskDone ? .taskDone : input.speaking ? .speaking : .composer
        case .history: return input.historyOpen ? .continueChat : .hidden
        case .settings: return .hidden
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
        case .approval, .question:
            return CGSize(width: max(least, maxWidth), height: min(max(least, ideal.height), max(least, maxHeight)))
        default:
            return CGSize(width: min(max(least, ideal.width), max(least, maxWidth)), height: max(least, ideal.height))
        }
    }
}
