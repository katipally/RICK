import AppKit
import Foundation
import FoundationModels
import RChat
import RHome

/// One short look back at a run that went wrong, from what the host itself recorded: the request, how it ended, the tools and their status, and the plan's checks.
/// Tools and apps are named only from host vocabularies, and no tool result, argument, reply or plan text is ever read, so nothing a page, app, server or screen wrote can become a lesson.
public enum Retrospective {
    static let instructions = """
        A task the assistant ran did not go as planned: it failed, was stopped, ran out of budget, or the user corrected it. The input names the request, how it ended, the tools it ran with their status, the plan's checks, and the user's correction when there is one. It holds no tool results.
        Reply with exactly NONE unless one short general rule would likely have avoided this next time. Otherwise reply with LESSON: and the rule as one instruction under 200 characters, for example: LESSON: Bring the app's window to the front before typing into it.
        Never write a rule about this one task's details, names, addresses, numbers, file paths, passwords, keys or anything personal. Never blame the user. When unsure, reply NONE.
        """
    static let replyTokens = 200, maxSteps = 16, cooldown = Duration.seconds(15 * 60)
    static let maxRequestCharacters = 200, maxRuleCharacters = 200
    private static let lessonPrefix = "LESSON:"

    /// A failed, stopped or limited turn that drove the computer, with at least two steps. A watch or background task that went wrong teaches nothing unless the person corrects it.
    public static func qualifies(_ ending: TurnEnding) -> Bool {
        let wentWrong = switch ending.end {
        case .failed, .stopped, .limited: true
        case .complete, .interrupted, .cutOff, .unavailable: false
        }
        return wentWrong && !ending.source.reportsBack && isRun(ending)
    }

    /// A watch run or task, or a turn that drove the computer, with at least two steps, however it ended. A correction looks back at such a run even when it completed.
    static func isRun(_ ending: TurnEnding) -> Bool {
        ending.steps.count >= 2 && (ending.source == .watch || ending.source == .task || ending.steps.contains { DriverToolNames.all.contains($0.name) })
    }

    /// Host signals only. O(steps + plan items).
    public static func digest(_ ending: TurnEnding, plan: PlanState, correction: String?) -> String {
        var lines = ending.request.map { ["Request: " + flat($0, maxRequestCharacters)] } ?? []
        lines.append("Ended: " + (correction == nil ? label(ending.end) : "corrected"))
        let steps = ending.steps.prefix(maxSteps).map { "- " + toolLabel($0.name) + ": " + $0.status.rawValue }
        if !steps.isEmpty { lines += ["Steps:"] + steps }
        let items = plan.items
        if !items.isEmpty {
            let unmet = items.compactMap { item -> String? in
                guard let check = item.check else { return nil }
                if case .checked = item.proof { return nil }
                return check.kind.rawValue + (appName(check.app).map { " in " + $0 } ?? "")
            }
            lines.append("Plan: \(items.count) steps, \(items.count { $0.status == .completed }) completed" + (unmet.isEmpty ? "" : ", checks not passed: " + unmet.joined(separator: ", ")))
        }
        if let correction { lines.append("Correction: " + flat(correction, maxRequestCharacters)) }
        return lines.joined(separator: "\n")
    }

    /// The rule after "LESSON:", or nil for NONE or anything else.
    static func lesson(from answer: String) -> String? {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(lessonPrefix), let line = text.dropFirst(lessonPrefix.count).split(whereSeparator: \.isNewline).first else { return nil }
        let rule = line.trimmingCharacters(in: .whitespaces)
        return rule.isEmpty || rule.count > maxRuleCharacters ? nil : rule
    }

    /// Asks the model and saves at most one tentative lesson under one journal group. Nil when nothing was saved.
    /// The rule must rest on the person's own words, their correction or else their request, and with neither the model is not asked. It replaces a lesson that already says the same;
    /// one the person wrote or edited is left alone and nothing is saved. `discarded` is asked once the answer is counted: true throws it away, as `CancellationError`.
    public static func run(_ ending: TurnEnding, plan: PlanState, correction: String?, backend: LocalBackend, lessons: MemoryStore,
                           discarded: @Sendable () async -> Bool = { false }) async throws -> MemoryFact? {
        guard let words = correction ?? ending.request else { return nil }
        let prompt = digest(ending, plan: plan, correction: correction)
        let session = LanguageModelSession(model: backend.model, instructions: instructions)
        let answer = try await session.respond(to: prompt, options: backend.options(maximumResponseTokens: replyTokens)).content
        await SideModel.spent(session, metered: backend.metered, characters: instructions.count + prompt.count + answer.count)
        try Task.checkCancellation()
        if await discarded() { throw CancellationError() }
        let tools = ending.steps.map { toolLabel($0.name) }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.prefix(8).joined(separator: ", ")
        guard let rule = lesson(from: answer),
              let vetted = Lessons.vet(rule, from: words, did: "Ended \(correction == nil ? label(ending.end) : "corrected") after: \(tools)") else { return nil }
        let similar = await lessons.search(vetted.lesson, limit: Lessons.perTurn).filter { MemorySuggestions.isKnown(vetted.lesson, among: [$0]) }
        guard !similar.contains(where: \.isProtected) else { return nil }
        let writer = MemoryWriter(path: .retrospective, surface: ending.channel == .notch ? ending.source.rawValue : ending.channel.rawValue)
        return try await MemoryJournalEntry.$currentGroup.withValue("retro-" + UUID().uuidString.prefix(8).lowercased()) {
            try await lessons.remember(vetted.lesson, source: words, origin: "chat", status: .tentative, replacing: similar.first?.id, did: vetted.did, writer: writer)
        }
    }

    static func label(_ end: ReplyEnd) -> String {
        switch end {
        case .complete: "complete"
        case .stopped: "stopped"
        case .interrupted: "interrupted"
        case .cutOff: "cut off"
        case .limited: "limited"
        case .failed: "failed"
        case .unavailable: "unavailable"
        }
    }

    /// The first word of a step's argument when it is a bare action name such as `save` or `search`. A driver, mail or other private tool's argument is the model's or the person's text, so it gives none,
    /// and a word past 20 characters or with anything but lowercase ASCII letters and underscores gives none, so outside text cannot pass a phrase through it.
    static func action(of step: ToolStep) -> String? {
        guard !SkillReview.privateTools.contains(step.name), let word = step.argument.split(whereSeparator: \.isWhitespace).first,
              word.count <= 20, word.allSatisfy({ $0 == "_" || ($0.isASCII && $0.isLowercase) }) else { return nil }
        return String(word)
    }

    /// Built-in tools Rick ships. A name outside this set may be one the model made up, so it is never passed on.
    static let builtInTools: Set<String> = DriverToolNames.all.union(SkillReview.privateTools).union([
        "agents", "app", "apps", "ask_user", "automation", "board", "brief", "browse", "calendar", "card", "chat_search", "desktop_worker", "files", "generate_image",
        "memory", "memory_edit", "models", "react", "read_skill", "reminders", "schedule", "settings", "shell", "shortcuts", "system", "task", "wait_until", "walkthrough", "web",
        UpdatePlanArguments.toolName,
    ])

    /// A step's tool in host words: a built-in tool's own name, "connected tool" for an MCP tool (its server chose the name), else "other tool".
    static func toolLabel(_ name: String) -> String {
        name.hasPrefix("mcp_") ? "connected tool" : builtInTools.contains(name) ? name : "other tool"
    }

    private static let appFolders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/System/Library/CoreServices"]

    /// A check's app is the model's text, so it is named only as the installed app it resolves to, by that app's own file name, else as "an app". O(app folders).
    static func appName(_ app: String) -> String? {
        guard !app.isEmpty else { return nil }
        let bundled = app.contains(" ") ? nil : NSWorkspace.shared.urlForApplication(withBundleIdentifier: app)
        let named = app.contains("/") || app.hasPrefix(".") ? nil : appFolders.lazy.map { URL(filePath: $0).appending(path: app + ".app") }.first { FileManager.default.fileExists(atPath: $0.path) }
        return (bundled ?? named)?.deletingPathExtension().lastPathComponent ?? "an app"
    }

    private static func flat(_ text: String, _ limit: Int) -> String {
        String(text.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(limit))
    }
}
