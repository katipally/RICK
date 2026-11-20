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

    public static let walkthroughGuidance = "The user wants to learn how, so teach with walkthrough (search for it): read the screen, plan the steps for the app as it is now, and start it. Rick points and speaks; the user does each step. Do not click or type for them unless they ask you to do it instead."

    public static let guidance = "This request is host-enforced read-only. Reading tools (web, file and calendar reads, contacts, memory and schedule lists) still work, and every change to files, calendar, reminders, clipboard, Mail, Messages, Shortcuts, memory or schedules is refused. So are shell, notifications, image generation, the board, external tools and tasks. On the desktop only computer reads (apps, windows, get_window_state) and navigation (launch an app, file or web or Settings URL, window raise, scroll with no element_token) work; click, type, set_value, keys, menu and desktop_worker are refused. To read selected text, read the app's window by its exact bundle ID. Read the relevant workflow and return a draft in chat."
}

/// The read-only turn's `computer`: the same tool, limited to reading.
struct ReadOnlyComputerTool: Tool, ReadOnlyCall {
    let name = "computer"
    /// The same words and schema as `ComputerTool`, so a read-only turn lists the identical tool and the model's prompt cache holds; the refusal happens when an input is called.
    var description: String { ComputerTool(control: control).description }
    let control: @MainActor @Sendable () throws -> AppControl
    func call(arguments: ComputerAction) async throws -> PictureResult {
        guard arguments.isObservation || arguments.navigates else {
            return PictureResult("read_only_boundary: No input was dispatched. This request forbids editing. Use apps, windows, get_window_state or verify to read, launch (with urls, such as an x-apple.systempreferences pane) or window raise to navigate, then return the requested draft in chat.")
        }
        return try await ComputerTool(control: control).call(arguments: arguments)
    }
}

extension ComputerAction {
    private static let navigableSchemes: Set<String> = ["http", "https", "file", "x-apple.systempreferences"]

    /// Changes what is on screen and nothing the user stored, so a read-only turn may do it. A click, key or menu choice cannot be told from an edit by its arguments, so none of them is.
    var navigates: Bool {
        guard !isBatch else { return false }
        switch action {
        case .launch: return (args ?? []).isEmpty && (urls ?? []).allSatisfy { Self.navigableSchemes.contains(URL(string: $0)?.scheme?.lowercased() ?? "file") }
        case .window: return body.trimmingCharacters(in: .whitespaces).lowercased() == "raise"
        case .scroll: return token.isEmpty
        default: return false
        }
    }
}
