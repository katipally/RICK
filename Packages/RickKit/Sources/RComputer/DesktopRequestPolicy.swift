import Foundation
import FoundationModels
import RChat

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

    public static let guidance = "This request is host-enforced read-only. Reading tools (web, file and calendar reads, contacts, memory and schedule lists) still work, and every change to files, calendar, reminders, clipboard, Mail, Messages, Shortcuts, memory or schedules is refused. So are shell, notifications, image generation, the board, external tools and tasks. On the desktop only computer apps, windows, look and verify, and screen_context, work; desktop_worker is refused. To read selected text, look at the app by its exact bundle ID. Read the relevant workflow and return a draft in chat."
}

/// The read-only turn's `computer`: the same tool, limited to reading.
struct ReadOnlyComputerTool: Tool {
    let name = "computer"
    /// The same words and schema as `ComputerTool`, so a read-only turn lists the identical tool and the model's prompt cache holds; the refusal happens when an input is called.
    var description: String { ComputerTool(control: control).description }
    let control: @MainActor @Sendable () throws -> AppControl
    func call(arguments: ComputerAction) async throws -> PictureResult {
        guard arguments.isObservation else {
            return PictureResult("read_only_boundary: No input was dispatched. This request forbids editing. Use apps, windows, look or verify to read, then return the requested draft in chat.")
        }
        return try await ComputerTool(control: control).call(arguments: arguments)
    }
}
