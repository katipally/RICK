import CryptoKit
import Foundation
import RChat

/// Where a routine may run. `needsMac` waits for the Mac and wakes it; `anyDevice` runs on the Mac when it is awake and otherwise on an iPhone that claims the slot.
public enum RoutineLocation: String, Codable, Sendable, CaseIterable { case needsMac, anyDevice }

/// When a finished run tells the person: every time, only when the model's own end-of-run verdict says it is worth it, or never (the result still lands in the routine's thread).
public enum RoutineNotify: String, Codable, Sendable, CaseIterable { case always, worthIt, silent }

/// Why a slot did not run, kept on the run row so Activity can say it in words and the phone can list it.
public enum RunSkip: String, Codable, Sendable, CaseIterable {
    case macAsleep, previousRunning, capacity, offlineModel, blocked, missed, otherDevice, quietHours, notIdle, launchFailed, interrupted
}

/// What a run's model said about its own result, for `RoutineNotify.worthIt`.
public enum RunVerdict: String, Codable, Sendable { case notify, quiet }

/// Everything about how a routine runs that is neither its words nor its time. One JSON column, so a field added later needs no migration, and one synced field.
public struct RoutineOptions: Codable, Sendable, Equatable {
    public static let maxRetries = 5, maxMinutes = 24 * 60, maxTokens = 2_000_000, maxBackoff = 24 * 3600, maxPark = 7 * 24 * 60
    public static let minTokens = 1_000, minBackoff = 30, minPark = 1, defaultBackoff = 300, defaultPark = 240
    /// A time limit above one turn's own limit chains turns as a long job.
    public static let longRunMinutes = 10

    public var location = RoutineLocation.needsMac
    public var notify = RoutineNotify.always
    /// Output tokens one run may spend, across all its turns: a long job stops with a report line once its turns together reach it. Nil leaves each turn at the standard limit.
    public var tokens: Int?
    /// Wall time one run may take. Over `longRunMinutes` it runs as a long job. Nil takes the standard limit.
    public var minutes: Int?
    /// An explicit choice for this routine, in the form `--model` takes (`anthropic:claude-...`). Never a fallback: nil runs the model the person selected.
    public var model: String?
    public var retries = 0
    /// Seconds before the first retry; each later one waits twice as long.
    public var retryBackoff = RoutineOptions.defaultBackoff
    /// How long a run parked on an approval waits for an answer before the step is declined.
    public var parkMinutes = RoutineOptions.defaultPark
    /// The goal this routine advances.
    public var goalID: String?
    /// Whether this routine's next time may wake the Mac. Off keeps it from waking a sleeping Mac, and the run is skipped as missed.
    public var wake = true
    /// A prompt routine Rick made for itself, such as a habit's or a demo's, which stays a row and is never turned into a file.
    public var managed = false

    public init(location: RoutineLocation = .needsMac, notify: RoutineNotify = .always, tokens: Int? = nil, minutes: Int? = nil, model: String? = nil, retries: Int = 0,
                retryBackoff: Int = defaultBackoff, parkMinutes: Int = defaultPark, goalID: String? = nil, wake: Bool = true, managed: Bool = false) {
        self.location = location; self.notify = notify; self.tokens = tokens; self.minutes = minutes; self.model = model; self.retries = retries
        self.retryBackoff = retryBackoff; self.parkMinutes = parkMinutes; self.goalID = goalID; self.wake = wake; self.managed = managed
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        location = (try? c.decodeIfPresent(RoutineLocation.self, forKey: .location)) ?? .needsMac
        notify = (try? c.decodeIfPresent(RoutineNotify.self, forKey: .notify)) ?? .always
        tokens = try c.decodeIfPresent(Int.self, forKey: .tokens)
        minutes = try c.decodeIfPresent(Int.self, forKey: .minutes)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        retries = try c.decodeIfPresent(Int.self, forKey: .retries) ?? 0
        retryBackoff = try c.decodeIfPresent(Int.self, forKey: .retryBackoff) ?? Self.defaultBackoff
        parkMinutes = try c.decodeIfPresent(Int.self, forKey: .parkMinutes) ?? Self.defaultPark
        goalID = try c.decodeIfPresent(String.self, forKey: .goalID)
        wake = try c.decodeIfPresent(Bool.self, forKey: .wake) ?? true
        managed = try c.decodeIfPresent(Bool.self, forKey: .managed) ?? false
    }

    public var runsAsLongJob: Bool { (minutes ?? 0) > Self.longRunMinutes }

    /// Seconds to wait before retry number `attempt` (from 1).
    public func backoff(attempt: Int) -> TimeInterval { TimeInterval(min(retryBackoff << min(max(attempt - 1, 0), 10), Self.maxBackoff)) }

    public func validate() throws {
        if let tokens, !(Self.minTokens...Self.maxTokens).contains(tokens) { throw RoutineError("A token budget takes \(Self.minTokens.formatted()) to \(Self.maxTokens.formatted()).") }
        if let minutes, !(1...Self.maxMinutes).contains(minutes) { throw RoutineError("A time limit takes 1 to \(Self.maxMinutes) minutes.") }
        if let model, ModelArgument(model) == nil { throw RoutineError(ModelArgument.usage) }
        guard (0...Self.maxRetries).contains(retries) else { throw RoutineError("Retries take 0 to \(Self.maxRetries).") }
        guard (Self.minBackoff...Self.maxBackoff).contains(retryBackoff) else { throw RoutineError("A retry delay takes \(Self.minBackoff) seconds to 24 hours.") }
        guard (Self.minPark...Self.maxPark).contains(parkMinutes) else { throw RoutineError("A wait for approval takes 1 minute to 7 days.") }
    }
}

extension RoutineOptions {
    /// What the model is told at the end of a run's brief when the routine notifies only for what is worth it.
    public static let verdictInstruction = "End your final reply with one line, `VERDICT: notify` when the person should be told now or `VERDICT: quiet` when nothing needs their attention."

    /// The reply a run ends with when nothing needs the person: exactly this, or this with a short acknowledgement before or after it. The heartbeat's own token counts too.
    public static let silentToken = "ROUTINE_OK", heartbeatToken = "HEARTBEAT_OK", maxAck = 300

    public static func isSilent(_ reply: String) -> Bool {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        return [silentToken, heartbeatToken].contains { token in
            (text.hasPrefix(token) && text.count - token.count <= maxAck) || (text.hasSuffix(token) && text.count - token.count <= maxAck)
        }
    }

    /// The verdict a reply ends with, and the reply without that line. A reply with no verdict line has none, and notifies. A silent reply is quiet, with no text.
    public static func verdict(in reply: String) -> (verdict: RunVerdict?, text: String) {
        if isSilent(reply) { return (.quiet, "") }
        var lines = reply.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let at = lines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return (nil, reply) }
        let line = lines[at].trimmingCharacters(in: CharacterSet(charactersIn: " `*_\t")).lowercased()
        guard line.hasPrefix("verdict:") else { return (nil, reply) }
        let word = line.dropFirst("verdict:".count).trimmingCharacters(in: CharacterSet(charactersIn: " `*_\t."))
        guard let verdict = RunVerdict(rawValue: word) else { return (nil, reply) }
        lines.remove(at: at)
        return (verdict, lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether a finished run with this `verdict` should tell the person, under this policy.
    public func notifies(verdict: RunVerdict?) -> Bool {
        switch notify {
        case .always: true
        case .worthIt: verdict != .quiet
        case .silent: false
        }
    }
}

/// Binds a routine's grants to the words they were given for, so editing the prompt ends them.
public enum PromptHash {
    public static func of(_ prompt: String) -> String { SHA256.hash(data: Data(prompt.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() }
}
