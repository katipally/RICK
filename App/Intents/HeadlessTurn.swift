import RChat
import RCore
import REngine

/// One question answered through the engine, the way `rick run` does it, so a Shortcut gets the same route, tools and limits as the command line and the chat is kept in History.
/// Nobody watches an intent, so an approval that was not already granted is denied instead of waiting.
enum HeadlessTurn {
    static let answerWait = Duration.seconds(90)

    private struct Ended: Sendable {
        let text: String
        let failure: String?
        let outcome: TaskOutcome?
    }

    static func answer(_ question: String, engine: Engine) async throws -> String {
        let record: TaskRecord
        do {
            guard case .task(let started) = try await engine.perform(.run(goal: question, options: RunOptions(surface: "intent", unattended: true))) else { throw RickIntentError.failed("") }
            record = started
        } catch let error as EngineError {
            throw RickIntentError.failed(error.message)
        }
        let events = try await engine.subscribe(task: record.id, since: 0).events
        let ended = await withTaskCancellationHandler {
            await bounded(by: answerWait, fallback: nil) { () -> Ended? in
                var text = "", failure: String?
                for await envelope in events {
                    switch envelope.event {
                    case .textDelta(let more): text += more
                    case .textSnapshot(let snapshot): text = snapshot
                    case .failed(let message): failure = message
                    case .turnEnded(_, let outcome): return Ended(text: text, failure: failure, outcome: outcome)
                    default: break
                    }
                }
                return Ended(text: text, failure: failure ?? String(localized: "It stopped before it finished."), outcome: .interrupted)
            }
        } onCancel: {
            Task { _ = try? await engine.perform(.stop(task: record.id)) }
        }
        try Task.checkCancellation()
        guard let ended else {
            _ = try? await engine.perform(.stop(task: record.id))
            throw RickIntentError.timedOut
        }
        let reply = ended.text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch ended.outcome {
        case .modelUnavailable?: throw RickIntentError.noModel(ended.failure ?? "")
        case .failed?, .interrupted?, .cancelled?: throw RickIntentError.failed(ended.failure ?? String(localized: "It was stopped."))
        default:
            guard !reply.isEmpty else { throw RickIntentError.failed(ended.failure ?? String(localized: "It had nothing to say.")) }
            return reply
        }
    }
}
