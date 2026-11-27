import Foundation
import FoundationModels
import RChat
import RHome

/// How a turn ended, for what the app learns from it.
public struct TurnEnding: Sendable {
    public var end: ReplyEnd
    public var source: TurnSource
    public var channel: TurnChannel
    /// The person's own typed or spoken words (`isPersonsOwnRequest`, no mention), else nil.
    public var goal: String?
    /// `job.userWords` when not empty, else a routine's stored prompt (`storedPrompt`), else nil: never a brief a model wrote.
    public var request: String?
    public var steps: [ToolStep]
    public var reply: String
    public var conversation: String?
    public var taskID: TaskID?

    public init(end: ReplyEnd, source: TurnSource, channel: TurnChannel, goal: String?, request: String?, steps: [ToolStep], reply: String, conversation: String?, taskID: TaskID?) {
        self.end = end; self.source = source; self.channel = channel; self.goal = goal; self.request = request
        self.steps = steps; self.reply = reply; self.conversation = conversation; self.taskID = taskID
    }
}

/// After a delivered reply, decides whether the work is worth keeping as a skill. It is cheap by construction: only a clean multi-step
/// turn qualifies, at most once per `cooldown`, with one short model call over a digest of a few hundred tokens. A skill is saved with no approval, so
/// the request must be a short single line: pasted text and mentions are not told apart from typed words, and a line this short leaves little room for an
/// instruction. When a turn read outside content, the digest holds only that request and the tool names, so no tool result or argument reaches the skill.
/// The caller runs it off the reply's path and, on the on-device model, cancels it when the next turn starts. What it writes passes the checks every skill write passes, see `SkillLibrary.saveLearned`.
/// A turn that read a learned skill and then went wrong, or that the person corrected, patches that skill instead, see `SkillLibrary.updateLearned`.
public struct SkillReview: Sendable {
    public static let minSteps = 4
    public static let cooldown = Duration.seconds(10 * 60)
    static let maxDigestSteps = 12
    static let maxRequestCharacters = 200
    /// Their arguments are the user's own text, so the digest names the tool and nothing more.
    static let privateTools = DriverToolNames.all.union(["mail", "messages", "contacts", "clipboard", "notify"])
    static let instructions = """
        You decide whether a finished task is worth saving as a reusable skill. Reply with exactly NONE unless the same kind of task will likely come back and the steps are general. \
        Otherwise reply with one SKILL.md and nothing else: a --- frontmatter block with `name` (lowercase, hyphenated) and `description` (one sentence saying when to use it), then numbered steps. \
        Write the steps for any similar task, from the request and the tool names alone. Never include names, addresses, numbers, file paths, passwords, keys or anything personal.
        """
    static let patchInstructions = """
        A learned skill was read in a task that went wrong or that the person corrected. Reply with exactly NONE unless the skill's steps should change. \
        Otherwise reply with the whole corrected SKILL.md and nothing else: the same `name`, the same frontmatter and numbered steps. Change only what the task shows was wrong. \
        Never include names, addresses, numbers, file paths, passwords, keys or anything personal.
        """
    static let patchTokens = 800
    /// Openings that both push back and point at what Rick just did. A bare "no", "no thanks", "actually, also ..." or "instead of that, let's ..." is left out: it is as often a new request.
    private static let correction = NSRegularExpression.constant(#"""
        ^\s*(?:
          (?:no|nope|nah)\b[\s,.!]*(?:i\ meant|i\ said|i\ asked|i\ wanted|not\ (?:that|this|the|what|there|like)|that'?s\ (?:not|wrong)|wrong|you\ (?:should|were\ supposed)|use|try|it'?s\ (?:not|wrong|the\ other)|the\ other)
          | (?:actually|instead)\b[\s,]*(?:no\b|not\b|i\ meant|that'?s\ (?:not|wrong)|wrong)
          | wrong\b | not\ (?:that|what\ i)\b | i\ meant\b | i\ said\b | you\ should\ have\b | you\ were\ supposed\ to\b
          | that'?s\ (?:not\ (?:what|it|right|correct)|wrong|incorrect)\b | this\ is\ (?:wrong|not\ what)\b | don'?t\ do\ (?:that|this|it)\b
        )
        """#, options: [.caseInsensitive, .allowCommentsAndWhitespace])

    public struct Turn: Sendable {
        public var request: String
        public var steps: [ToolStep]
        public var reply: String
        public var end: ReplyEnd
        public init(request: String, steps: [ToolStep], reply: String, end: ReplyEnd = .complete) { self.request = request; self.steps = steps; self.reply = reply; self.end = end }
    }

    let model: any LanguageModel
    let library: SkillLibrary
    public var replyTokens = 450
    /// Billed per token, so what the review spends counts toward the background budget. Set from the backend's `metered`.
    public var metered = false
    public init(model: any LanguageModel, library: SkillLibrary) { self.model = model; self.library = library }

    /// A turn that ran enough tools, none of which failed or were declined, and ended on its own.
    /// A learned skill steers later turns, so a turn that read outside content still qualifies but is digested without anything the outside wrote, see `digest`.
    public static func qualifies(steps: [ToolStep], end: ReplyEnd?) -> Bool {
        end == .complete && steps.count >= minSteps && steps.allSatisfy { $0.status == .done }
    }

    /// Whether a request opens by saying Rick's last reply was wrong. Never after no reply, or after one that ended on a question, since then "no" is an answer.
    /// Curly apostrophes, accents and full-width forms are folded first. O(1): only the start of the request and the end of the reply are read.
    public static func isCorrection(_ request: String, after reply: String?) -> Bool {
        guard let last = reply?.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\"'\u{201D}\u{2019})*_"))).last, !"?\u{FF1F}\u{061F}".contains(last) else { return false }
        let opening = String(request.prefix(60)).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return correction.hasMatch(in: opening.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'"))
    }

    /// The skill the turn last read, or nil when it read none.
    public static func skillRead(in steps: [ToolStep]) -> String? {
        steps.last { $0.name == "read_skill" && $0.status == .done }.map { String($0.argument.prefix { $0 != "/" }) }
    }

    /// Whether a request reads as something the person typed, not a paste or a mention: one line within `maxRequestCharacters`. O(length).
    public static func isTypedRequest(_ request: String) -> Bool {
        request.count <= maxRequestCharacters && !request.contains(where: \.isNewline)
    }

    static func readsOutside(_ steps: [ToolStep]) -> Bool { steps.contains(where: \.readsOutsideContent) }

    /// The saved skill, or nil when the model sees nothing worth keeping. With `patching` the named learned skill is corrected in place and nothing new is saved.
    /// `discarded` is asked once the answer is counted: true throws it away, as `CancellationError`.
    public func run(_ turn: Turn, patching name: String? = nil, discarded: @Sendable () async -> Bool = { false }) async throws -> RickSkill? {
        guard Self.isTypedRequest(turn.request) else { return nil }
        var prompt = Self.digest(turn)
        if let name {
            guard await library.isLearned(name), let current = try? await library.read(name: name) else { return nil }
            prompt += "\nSkill:\n" + current
        }
        let session = LanguageModelSession(model: model, instructions: name == nil ? Self.instructions : Self.patchInstructions)
        let answer = try await session.respond(to: prompt, options: GenerationOptions(maximumResponseTokens: name == nil ? replyTokens : max(replyTokens, Self.patchTokens))).content
        await SideModel.spent(session, metered: metered, characters: prompt.count + answer.count)
        try Task.checkCancellation()
        if await discarded() { throw CancellationError() }
        guard let source = Self.skillSource(from: answer) else { return nil }
        guard let name else { return try await library.saveLearned(source, request: turn.request) }
        return try await library.updateLearned(name: name, source: source)
    }

    /// Arguments are written by the model and the reply summarizes what it read, so once a turn read outside content either could carry an injected instruction.
    /// Such a turn is digested as the request and the tool names only. Cost is O(steps).
    public static func digest(_ turn: Turn) -> String {
        let tainted = readsOutside(turn.steps)
        let steps = turn.steps.prefix(maxDigestSteps).map { step in
            let detail = tainted || privateTools.contains(step.name) || step.argument.isEmpty ? "" : ": " + String(step.argument.prefix(100))
            return "- \(step.name)\(detail)"
        }.joined(separator: "\n")
        return "Request: \(turn.request.prefix(maxRequestCharacters))\nSteps:\n\(steps)" + (tainted ? "" : "\nOutcome: \(turn.reply.prefix(300))")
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
    public static let maxLearned = 30
    static let maxLearnedCharacters = 2_500
    private static let learnedMarker = "LEARNED"
    private static let requestPrefix = "Request: "
    static let privateData = NSRegularExpression.constant(#"[\w.+-]+@[\w-]+\.[\w.-]+|\+?\d[\d ()-]{8,}\d|/Users/[^\s/]+|~/[^\s]+"#)

    /// Saves a skill the model wrote about a finished task. It must be new, short, and free of secrets and personal data (the memory
    /// store's guard, plus emails, phone numbers and paths under a home folder). At the cap, the least recently read learned skill is archived to make room; undo is `remove(name:)`.
    /// `request`, the words it was learned from, goes in the marker as a `Request:` line.
    @discardableResult
    public func saveLearned(_ source: String, request: String = "") throws -> RickSkill {
        let skill = try checkedLearned(source)
        guard try !list().contains(where: { $0.name == skill.name }) else { throw ChatError.invalidRequest("A skill named \(skill.name) already exists.") }
        let folder = directory.appendingPathComponent(skill.name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: folder.path) else { throw ChatError.invalidRequest("A skill folder named \(skill.name) already exists.") }
        while learnedCount() >= Self.maxLearned { try archiveLeastRecentlyRead() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try Data(source.utf8).write(to: folder.appendingPathComponent("SKILL.md"), options: .atomic)
            let asked = request.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            let marker = "Written by Rick after a finished task. Remove this folder to undo.\n" + (asked.isEmpty ? "" : Self.requestPrefix + asked + "\n")
            try Data(marker.utf8).write(to: folder.appendingPathComponent(Self.learnedMarker), options: .atomic)
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
        return try RickSkill.parse(source, directory: folder)
    }

    /// Replaces the text of a skill Rick learned, under the same checks as `saveLearned`. The text it replaced stays in `SKILL.md.prev` beside it; copy that back to undo.
    @discardableResult
    public func updateLearned(name: String, source: String) throws -> RickSkill {
        let skill = try checkedLearned(source)
        guard skill.name == name else { throw ChatError.invalidRequest("A patch keeps the skill name \(name).") }
        guard isLearned(name) else { throw ChatError.invalidRequest("Only a skill Rick learned can be patched.") }
        let folder = directory.appendingPathComponent(name, isDirectory: true), file = folder.appendingPathComponent("SKILL.md")
        try Data(contentsOf: file).write(to: folder.appendingPathComponent("SKILL.md.prev"), options: .atomic)
        try Data(source.utf8).write(to: file, options: .atomic)
        return try RickSkill.parse(source, directory: folder)
    }

    public func isLearned(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).appendingPathComponent(Self.learnedMarker).path)
    }

    /// Stamps a learned skill as just read; the stamp is the marker file's modification time. Other skills have none.
    func markRead(_ name: String) {
        guard isLearned(name) else { return }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: directory.appendingPathComponent(name).appendingPathComponent(Self.learnedMarker).path)
    }

    /// Skills moved out of use, sorted by name. They are not listed, indexed or readable until restored.
    public func archived() -> [RickSkill] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in (try? safeRead(root: folder, relativePath: "SKILL.md")).flatMap { try? RickSkill.parse($0, directory: folder) } }.sorted { $0.name < $1.name }
    }

    /// Puts an archived skill back, as the most recently read. It throws when the name has been taken since.
    public func restore(_ skill: RickSkill) throws {
        guard let folder = skill.directory, folder.deletingLastPathComponent().lastPathComponent == archive.lastPathComponent else { return }
        let target = directory.appendingPathComponent(skill.name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: target.path), try !list().contains(where: { $0.name == skill.name }) else { throw ChatError.invalidRequest("A skill named \(skill.name) already exists.") }
        try FileManager.default.moveItem(at: folder, to: target)
        markRead(skill.name)
    }

    private var archive: URL { directory.appendingPathComponent(".archive", isDirectory: true) }

    /// The skills Rick learned, newest saved first. O(n log n).
    public func learnedSkills() -> [LearnedSkill] {
        learnedFolders().compactMap { folder -> LearnedSkill? in
            guard let source = try? safeRead(root: folder, relativePath: "SKILL.md"), let skill = try? RickSkill.parse(source, directory: folder) else { return nil }
            let marker = folder.appendingPathComponent(Self.learnedMarker)
            let dates = try? FileManager.default.attributesOfItem(atPath: marker.path)
            let request = ((try? String(contentsOf: marker, encoding: .utf8)) ?? "").split(separator: "\n")
                .first { $0.hasPrefix(Self.requestPrefix) }.map { String($0.dropFirst(Self.requestPrefix.count)) } ?? ""
            return LearnedSkill(name: skill.name, description: skill.description, request: request,
                                saved: dates?[.creationDate] as? Date ?? .distantPast, lastRead: dates?[.modificationDate] as? Date ?? .distantPast,
                                patched: FileManager.default.fileExists(atPath: folder.appendingPathComponent("SKILL.md.prev").path))
        }.sorted { $0.saved != $1.saved ? $0.saved > $1.saved : $0.name < $1.name }
    }

    /// Puts `SKILL.md.prev` back over `SKILL.md` and removes it, undoing the last patch.
    public func revertLearned(name: String) throws {
        let folder = directory.appendingPathComponent(name, isDirectory: true), previous = folder.appendingPathComponent("SKILL.md.prev")
        guard !name.contains("/"), isLearned(name), FileManager.default.fileExists(atPath: previous.path) else { throw ChatError.invalidRequest("The skill \(name) has no earlier version to go back to.") }
        try Data(contentsOf: previous).write(to: folder.appendingPathComponent("SKILL.md"), options: .atomic)
        try FileManager.default.removeItem(at: previous)
    }

    /// Moves a learned skill to `.archive`, as the cap does.
    public func archiveLearned(name: String) throws {
        guard !name.contains("/"), isLearned(name) else { throw ChatError.invalidRequest("No skill Rick learned is named \(name).") }
        try moveToArchive(directory.appendingPathComponent(name, isDirectory: true))
    }

    private func checkedLearned(_ source: String) throws -> RickSkill {
        let skill = try RickSkill.parse(source)
        guard source.count <= Self.maxLearnedCharacters else { throw ChatError.invalidRequest("A learned skill is limited to \(Self.maxLearnedCharacters) characters.") }
        guard !SecretGuard.looksSecret(source),
              !Self.privateData.hasMatch(in: source) else {
            throw ChatError.invalidRequest("The skill held something private, so it was not saved.")
        }
        return skill
    }

    private func learnedFolders() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(Self.learnedMarker).path) }
    }

    private func learnedCount() -> Int { learnedFolders().count }

    /// Never deletes: the folder moves to `.archive`. Ties go to the earlier name, so the pick is the same every time. O(n log n).
    private func archiveLeastRecentlyRead() throws {
        let read = { (folder: URL) in (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(Self.learnedMarker).path)[.modificationDate] as? Date) ?? .distantPast }
        guard let oldest = learnedFolders().min(by: { (read($0), $0.lastPathComponent) < (read($1), $1.lastPathComponent) }) else { return }
        try moveToArchive(oldest)
    }

    private func moveToArchive(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        var target = archive.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
        if FileManager.default.fileExists(atPath: target.path) { target = archive.appendingPathComponent("\(folder.lastPathComponent)-\(Int(Date().timeIntervalSince1970))", isDirectory: true) }
        try FileManager.default.moveItem(at: folder, to: target)
    }
}

/// A skill Rick learned, as Settings lists it.
public struct LearnedSkill: Sendable, Identifiable, Equatable {
    public var id: String { name }
    public var name: String
    public var description: String
    /// The request it was learned from; "" for one saved before requests were kept.
    public var request: String
    /// When the `LEARNED` marker was created.
    public var saved: Date
    /// The marker's modification date, which `markRead` stamps.
    public var lastRead: Date
    /// `SKILL.md.prev` exists, so `revertLearned` can undo the last patch.
    public var patched: Bool
}
