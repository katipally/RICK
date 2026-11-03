import Foundation
import FoundationModels
import RHome

/// After a delivered reply, decides whether the work is worth keeping as a skill. It is cheap by construction: only a clean multi-step
/// turn qualifies, at most once per `cooldown`, with one short model call over a digest of a few hundred tokens. The caller runs it off the
/// reply's path and cancels it when the next turn starts. What it writes passes the checks every skill write passes, see `SkillLibrary.saveLearned`.
public struct SkillReview: Sendable {
    public static let minSteps = 4
    public static let cooldown = Duration.seconds(10 * 60)
    static let maxDigestSteps = 12
    /// Their arguments are the user's own text, so the digest names the tool and nothing more.
    static let privateTools: Set<String> = ["mail", "messages", "contacts", "clipboard", "notify", "computer", "act"]
    static let instructions = """
        You decide whether a finished task is worth saving as a reusable skill. Reply with exactly NONE unless the same kind of task will likely come back and the steps are general. \
        Otherwise reply with one SKILL.md and nothing else: a --- frontmatter block with `name` (lowercase, hyphenated) and `description` (one sentence saying when to use it), then numbered steps. \
        Write the steps for any similar task. Never include names, addresses, numbers, file paths, passwords, keys or anything personal.
        """

    public struct Turn: Sendable {
        public var request: String
        public var steps: [ToolStep]
        public var reply: String
        public init(request: String, steps: [ToolStep], reply: String) { self.request = request; self.steps = steps; self.reply = reply }
    }

    let model: any LanguageModel
    let library: SkillLibrary
    public var replyTokens = 450
    public init(model: any LanguageModel, library: SkillLibrary) { self.model = model; self.library = library }

    /// Tools whose output holds nothing a web page, sender or server wrote. A tool missing here, including one added later, counts as outside content.
    static let ownContentTools: Set<String> = ["remember", "forget", "apps", "shortcuts", "reminders", "read_skill", "notify"]
    private static let readingActions: Set<String> = ["read", "list", "search"]

    /// A turn that ran enough tools, none of which failed or were declined, none of which read outside content, and ended on its own.
    /// A learned skill steers later turns, so a turn that read anything an outsider could have written never qualifies.
    public static func qualifies(steps: [ToolStep], end: ReplyEnd?) -> Bool {
        end == .complete && steps.count >= minSteps && steps.allSatisfy { $0.status == .done } && !readsOutside(steps)
    }

    static func readsOutside(_ steps: [ToolStep]) -> Bool { steps.contains(where: readsOutside) }

    private static func readsOutside(_ step: ToolStep) -> Bool {
        if step.result.localizedCaseInsensitiveContains("untrusted") { return true }
        if step.name != "files" { return !ownContentTools.contains(step.name) }
        let parts = step.argument.split(separator: " ", maxSplits: 1).map(String.init)
        guard readingActions.contains(parts.first ?? "") else { return false }
        return !inWorkFolder(parts.count > 1 ? parts[1] : "")
    }

    /// Relative paths start at home, so only `Rick/` there is Rick's own. A clipped path may hide a `..`, so it is outside.
    private static func inWorkFolder(_ raw: String) -> Bool {
        let home = NSHomeDirectory() + "/"
        var path = raw
        if path.hasPrefix("~/") { path.removeFirst(2) } else if path.hasPrefix(home) { path.removeFirst(home.count) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !raw.hasSuffix("…") && parts.first == "Rick" && !parts.contains("..")
    }

    /// The saved skill, or nil when the model sees nothing worth keeping.
    public func run(_ turn: Turn) async throws -> RickSkill? {
        guard !Self.readsOutside(turn.steps) else { return nil }
        let session = LanguageModelSession(model: model, instructions: Self.instructions)
        let answer = try await session.respond(to: Self.digest(turn), options: GenerationOptions(maximumResponseTokens: replyTokens)).content
        try Task.checkCancellation()
        guard let source = Self.skillSource(from: answer) else { return nil }
        return try await library.saveLearned(source)
    }

    static func digest(_ turn: Turn) -> String {
        let steps = turn.steps.prefix(maxDigestSteps).map { step in
            let detail = privateTools.contains(step.name) || step.argument.isEmpty ? "" : ": " + String(step.argument.prefix(100))
            return "- \(step.name)\(detail)"
        }.joined(separator: "\n")
        return "Request: \(turn.request.prefix(400))\nSteps:\n\(steps)\nOutcome: \(turn.reply.prefix(300))"
    }

    static func skillSource(from answer: String) -> String? {
        var text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().joined(separator: "\n")
            if let fence = text.range(of: "```", options: .backwards) { text = String(text[..<fence.lowerBound]) }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.hasPrefix("---") ? text : nil
    }
}

extension SkillLibrary {
    static let maxLearned = 30
    static let maxLearnedCharacters = 2_500
    private static let learnedMarker = "LEARNED"
    private static let privateData = try! NSRegularExpression(pattern: #"[\w.+-]+@[\w-]+\.[\w.-]+|\+?\d[\d ()-]{8,}\d|/Users/[^\s/]+|~/[^\s]+"#)

    /// Saves a skill the model wrote about a finished task. It must be new, short, and free of secrets and personal data (the memory
    /// store's guard, plus emails, phone numbers and paths under a home folder). Learned skills are capped; undo is `remove(name:)`.
    @discardableResult
    public func saveLearned(_ source: String) throws -> RickSkill {
        let skill = try RickSkill.parse(source)
        guard source.count <= Self.maxLearnedCharacters else { throw ChatError.invalidRequest("A learned skill is limited to \(Self.maxLearnedCharacters) characters.") }
        guard !SecretGuard.looksSecret(source),
              Self.privateData.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) == nil else {
            throw ChatError.invalidRequest("The skill held something private, so it was not saved.")
        }
        guard try !list().contains(where: { $0.name == skill.name }) else { throw ChatError.invalidRequest("A skill named \(skill.name) already exists.") }
        guard learnedCount() < Self.maxLearned else { throw ChatError.invalidRequest("The limit of \(Self.maxLearned) learned skills is reached. Remove some to learn more.") }
        let folder = directory.appendingPathComponent(skill.name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: folder.path) else { throw ChatError.invalidRequest("A skill folder named \(skill.name) already exists.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try Data(source.utf8).write(to: folder.appendingPathComponent("SKILL.md"), options: .atomic)
            try Data("Written by Rick after a finished task. Remove this folder to undo.\n".utf8).write(to: folder.appendingPathComponent(Self.learnedMarker), options: .atomic)
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
        return try RickSkill.parse(source, directory: folder)
    }

    private func learnedCount() -> Int {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(Self.learnedMarker).path) }.count
    }
}
