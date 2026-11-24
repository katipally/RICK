import Foundation
import RChat

/// Where an owner's text goes first. The order is the policy: a countdown can be stopped, an approval answered and a stop heard even while a turn runs.
public enum TelegramRoute: Equatable, Sendable {
    case cancelCountdown, answerApproval, stopEverything, status, message

    public static func of(_ text: String, countdownOpen: Bool, approvalWaiting: Bool) -> TelegramRoute {
        if countdownOpen, SpokenStop.matches(text) { return .cancelCountdown }
        if approvalWaiting, SpokenAnswer(heard: text) != .unclear { return .answerApproval }
        let typed = command(in: text)
        if typed == "stop" || SpokenStop.everything(text) { return .stopEverything }
        if typed == "status" || typed == "tasks" { return .status }
        return .message
    }

    /// `/stop` or `/stop@RickBot`, alone on the line.
    static func command(in text: String) -> String? {
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard word.hasPrefix("/"), !word.contains(where: \.isWhitespace) else { return nil }
        return word.dropFirst().split(separator: "@").first.map { $0.lowercased() }
    }
}
