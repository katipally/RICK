import Foundation
import FoundationModels
import RChat
import RCore

/// Conservative host restriction for explicit no-input requests. Matching can only
/// REMOVE capabilities; it never grants input or infers an authorization to edit.
public enum DesktopRequestPolicy {
    /// Phrases are scoped so they describe the whole request ("make report.txt read only" and "don't change the name" are not asks for a read-only turn). Case, spacing, curly apostrophes, "read-only" and "do not" are folded first, so phrases are written once. Linear in message length for a fixed phrase list.
    private static let phrases = ["read only:", "read only mode", "this is read only", "stay read only", "draft only", "show the draft", "draft here only",
                                  "don't change anything", "don't edit anything", "don't edit any file", "don't type anything", "don't touch anything", "don't modify anything",
                                  "without changing anything", "view only", "don't send any input", "no input to other apps"]

    public static func requiresReadOnly(_ request: String) -> Bool {
        let text = request.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "read-only", with: "read only").replacingOccurrences(of: "do not ", with: "don't ")
        return text.hasPrefix("read only") || phrases.contains(where: text.contains)
    }

    private static let teaching = PhraseList.set(String(localized: "request.teaching", defaultValue: "how do i|how can i|how to|show me how|teach me|walk me through", bundle: .module, comment: "Openings of a request to be taught how to do something rather than to have it done, separated by |, lowercase, no punctuation. Matched as whole words anywhere in the request."))

    /// A request to be taught, not to have something done: how do I, show me how. Such a turn is guided with `walkthrough`, which points and speaks and never acts.
    public static func wantsWalkthrough(_ request: String) -> Bool {
        let text = " " + PhraseList.normalize(request) + " "
        return teaching.contains { text.contains(" " + $0 + " ") }
    }

    public static let walkthroughGuidance = "The user wants to learn how, so teach with walkthrough (search for it): read the screen, plan the steps for the app as it is now, and start it. Rick points and speaks; the user does each step. Do not click or type for them unless they ask you to do it instead. Give every step in order, skipping none. When they say stop, call walkthrough stop and confirm in one short sentence. A walkthrough the person ended by typing stop is over without your knowing, so a new request always starts a new one."

    public static let guidance = "This request is host-enforced read-only. Reading tools (web, file and calendar reads, contacts, memory and schedule lists) still work, and every change to files, calendar, reminders, clipboard, Mail, Messages, Shortcuts, memory or schedules is refused. So are shell, notifications, image generation, board cards, external tools and tasks. On the desktop only reads (list_apps, list_windows, get_window_state, zoom, verify_state) and navigation (launch_app with a file, web or Settings URL, bring_to_front, scroll) work; click, type_text, set_value, press_key, hotkey, invoke_menu, run_steps and desktop_worker are refused with read_only_boundary. To read selected text, read the app's window by its pid. Read the relevant workflow and return a draft in chat."
}
