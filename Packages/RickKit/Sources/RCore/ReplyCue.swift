import Foundation

/// One pointing or ink instruction the model wrote inline in its reply as a tag such as `[point:12]`, read once by the reply parser. It belongs to the sentence before the tag:
/// `at` is where that sentence ends, so a surface that speaks the reply fires the cue as that sentence starts.
public struct ReplyCue: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable { case point, ink, clear }
    public enum Mark: String, Codable, Sendable { case box, arrow, circle, underline }
    public enum Target: Codable, Sendable, Equatable {
        /// A numbered control of the glance's controls map.
        case control(Int)
        /// A label as written on screen.
        case text(String)
        /// A spot in the glance picture, in its pixels. With a `display` (1-based, primary first, as board results number them) it is a screen point on that display instead.
        case pixel(x: Double, y: Double, display: Int?)
    }

    public var action: Action
    public var mark: Mark?
    public var target: Target?
    /// A few words to draw beside the mark, at most `ReplyCue.noteLimit` characters.
    public var note: String?
    /// UTF-8 offset in the reply text with its tags removed, just after the last non-space character before the tag.
    public var at: Int

    public static let noteLimit = 40

    public init(action: Action, mark: Mark? = nil, target: Target? = nil, note: String? = nil, at: Int) {
        self.action = action; self.mark = mark; self.target = target; self.note = note; self.at = at
    }
}
