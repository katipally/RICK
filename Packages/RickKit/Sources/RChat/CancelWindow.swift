import Foundation
import Observation

/// The short pause before an outward action that needed no card runs, so the person can still call it off. The notch shows `current` as a countdown with Cancel.
/// Actions that meet one at a time: a second waits for the first to end, so every countdown gets its whole window on screen.
@MainActor @Observable
public final class CancelWindow {
    public struct Pending: Equatable, Identifiable, Sendable {
        public let id: UUID
        /// What will happen, in the words of the approval summary's first line.
        public let headline: String
        public let endsAt: Date
        /// The medium of the turn whose action waits, so the countdown shows where the person is.
        public let channel = TurnChannel.current

        /// Whole seconds left, rounded up so the last tick reads 1 and never 0.
        public func remaining(at date: Date) -> Int { max(0, Int(endsAt.timeIntervalSince(date).rounded(.up))) }
    }

    public static let standard = Duration.seconds(5)

    private let window: Duration

    /// Where the countdown shows: a phone shows it as a message with a Stop button. Called when a countdown starts and when it ends.
    @ObservationIgnored public var onChange: ((Pending?) -> Void)?
    public private(set) var current: Pending? { didSet { onChange?(current) } }
    @ObservationIgnored private var sleeper: Task<Void, any Error>?
    @ObservationIgnored private var line: Task<Void, Never>?

    public init(window: Duration = CancelWindow.standard) { self.window = window }

    /// True when the window ran out and the action may go ahead, false when the person cancelled it. Throws `CancellationError` when the asking task is cancelled, which also ends the countdown.
    public func confirm(_ headline: String, window length: Duration? = nil) async throws -> Bool {
        let ahead = line
        let mine = Task<Bool, any Error> { @MainActor in
            await ahead?.value
            return try await self.count(headline, window: length ?? self.window)
        }
        line = Task { _ = try? await mine.value }
        return try await withTaskCancellationHandler { try await mine.value } onCancel: { mine.cancel() }
    }

    /// Calls off the action whose countdown is showing. Does nothing when none is.
    public func cancel() { sleeper?.cancel() }

    private func count(_ headline: String, window: Duration) async throws -> Bool {
        let pending = Pending(id: UUID(), headline: headline, endsAt: Date.now.addingTimeInterval(Double(window.components.seconds) + Double(window.components.attoseconds) / 1e18))
        let timer = Task { try await Task.sleep(for: window) }
        sleeper = timer
        current = pending
        defer { if current?.id == pending.id { current = nil; sleeper = nil } }
        do { try await withTaskCancellationHandler { try await timer.value } onCancel: { timer.cancel() } } catch {
            try Task.checkCancellation()
            return false
        }
        return true
    }
}
