import Foundation

/// The person's thumbs up or down on one of Rick's replies, with the short reason they may give for a down.
public struct MessageRating: Sendable, Equatable, Hashable {
    public enum Value: Int, Sendable { case down = -1, up = 1 }

    public static let reasonLimit = 200

    public var value: Value
    public var reason: String?

    public init(_ value: Value, reason: String? = nil) {
        self.value = value
        let trimmed = reason?.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        self.reason = value == .down ? trimmed.flatMap { $0.isEmpty ? nil : String($0.prefix(Self.reasonLimit)) } : nil
    }
}
