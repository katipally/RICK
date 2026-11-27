import RChat
import RMCP
import RTurn

extension TurnRunner {
    /// The skill a message picks: a skill chip anywhere in it, else `$name` as the first word of its text.
    public static func skillName(in content: [ContentBlock]) -> String? {
        for case .mention(let mention) in content where mention.kind == .skill { return mention.name }
        return RickSkill.invocation(in: content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: " "))
    }
}
