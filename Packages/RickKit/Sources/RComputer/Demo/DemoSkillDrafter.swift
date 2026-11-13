import Foundation

/// A skill drafted from a demo, ready for the person to read and change.
public struct DemoDraft: Sendable, Equatable {
    public var name: String
    public var description: String
    public var instructions: String

    public init(name: String, description: String, instructions: String) { self.name = name; self.description = description; self.instructions = instructions }

    /// The text of `SKILL.md`.
    public var source: String { "---\nname: \(name)\ndescription: \(description)\n---\n\(instructions)\n" }
}

/// Turns what the person did into steps any run can follow: the apps and controls by name, typed text as an example of what to type, and no secret. O(steps).
public enum DemoSkillDrafter {
    public static func draft(from steps: [DemoStep]) -> DemoDraft {
        var apps: [String] = []
        for step in steps where !apps.contains(step.app) { apps.append(step.app) }
        let list = apps.prefix(3).joined(separator: ", ") + (apps.count > 3 ? " and \(apps.count - 3) more" : "")
        let numbered = steps.map(sentence).enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let instructions = """
        # Repeat a demonstrated task

        The user showed this task once. Do the same job with their apps. Look at the screen before each step and match controls by their names, because windows and labels can differ. \
        Where a step shows typed text as an example, use the value the user gives for this run, and ask if none was given. Never type passwords or codes: stop and tell the user what is left. \
        If the computer tool offers the replay operation, call it first with this skill's name as the target: it plays the steps below by control name. If it stops, tell the user which step and why, and do not improvise or finish by hand. Without it, do the steps by hand.

        ## Steps

        \(numbered.isEmpty ? "No steps were recorded." : numbered)
        """
        return DemoDraft(name: slug(from: apps), description: String(("Repeat a task the user demonstrated in \(list.isEmpty ? "their apps" : list). Use when asked to do that task again.").prefix(300)), instructions: instructions)
    }

    private static func sentence(_ step: DemoStep) -> String {
        switch step.kind {
        case .open(let app): "Open \(app)."
        case .click(let app, let role, let title): title.isEmpty ? "In \(app), click the \(role) the demo clicked, found by looking." : "In \(app), click the \(title) \(role)."
        case .menu(let app, let path): "In \(app), choose \(path.joined(separator: " > "))."
        case .type(_, let text, let field): "Type the text for \(field.isEmpty ? "the focused field" : "the \(field) field"). The demo typed: \(quoted(text))"
        case .secret(_, let field): "The \(field.isEmpty ? "next" : field) field takes a secret. Do not type it: ask the user to enter it, then continue."
        case .uncaptured(_, let field): "Type the text for \(field.isEmpty ? "the focused field" : "the \(field) field"). The demo's text was not captured: use the value the user gives for this run, and ask if none was given."
        case .key(_, let combo): "Press \(combo)."
        case .visit(_, let url): "Go to \(url) (the address the demo was on)."
        }
    }

    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\"", with: "'").prefix(120) + (text.count > 120 ? "…" : "") + "\""
    }

    /// A skill name: lowercase letters and numbers joined by single hyphens, at most 64 characters, so `RickSkill.parse` accepts it.
    public static func slug(_ text: String) -> String {
        let words = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return String(words.joined(separator: "-").prefix(64)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private static func slug(from apps: [String]) -> String {
        let name = slug(apps.prefix(2).joined(separator: " "))
        return name.isEmpty ? "demo-task" : String("demo-" + name).prefix(64).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}
