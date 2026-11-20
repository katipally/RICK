import Foundation
import RChat
import REngine

enum Output { case human, json, stream }

struct RunSummary {
    var taskID: TaskID
    var exit: Exit = .failed
    var status: TaskStatus = .failed
    var text = ""
    var failure: String?
    var modelFailure: (kind: String, message: String, action: String?)?
    var steps = 0
    var rounds = 0
    var limit: TurnLimit?
    var usage = TurnUsage()
    var outcome: TaskOutcome?
    var verdict: OutcomeKind?
    var verdictDetail: String?
    var approvals: [String] = []
    var denied = false
}

/// Follows one task to its end: prints events as they arrive, asks approvals on the terminal, resumes by `seq` when the stream is cut,
/// and stops the task cleanly on Ctrl-C.
struct Follower {
    let client: EngineClient
    let env: CLIEnvironment
    var output: Output = .human
    var noWait = false
    var unattended = false
    let taskID: TaskID

    func run(since: UInt64) async -> RunSummary {
        var summary = RunSummary(taskID: taskID), last = since, printed = ""
        var prompt: (id: String, task: Task<Void, Never>)?
        defer { prompt?.task.cancel() }
        while true {
            do {
                let stream = try await client.subscribe(task: taskID, since: last)
                for try await envelope in stream.events {
                    last = envelope.seq
                    if output == .stream, let line = try? EventEnvelope.encoder.encode(envelope) { env.out(String(decoding: line, as: UTF8.self) + "\n") }
                    switch envelope.event {
                    case .textDelta(let text): summary.text += text; show(&printed, summary.text)
                    case .textSnapshot(let text): summary.text = text; show(&printed, text)
                    case .toolStarted(let name, _, _, let argument): summary.steps += 1; note("> \(name) \(argument.map { String($0.prefix { !$0.isNewline }.prefix(120)) } ?? "")")
                    case .toolFinished(let name, _, let status, _, let ms): note("  \(name) \(status?.rawValue ?? "done")" + (ms.map { " \($0) ms" } ?? ""))
                    case .notice(let text), .retrying(_, _, let text): note(text)
                    case .answered(let model, let provider): note("Answered by \(model) (\(provider)).")
                    case .widget(let id, let tree, let fallback): note("card \(id): \(tree.sources.isEmpty ? fallback : tree.text)")
                    case .widgetUpdate(let id, _, let fallback): note("card \(id) changed: \(fallback)")
                    case .image(let source): note("picture: \(source.name ?? source.file ?? "saved")")
                    case .failed(let message): summary.failure = message
                    case .modelFailure(let kind, let message, let actions): summary.modelFailure = (kind, message, actions.first)
                    case .approvalRequested(let id, let tool, _, let text, let risk, _):
                        summary.approvals.append(id)
                        if noWait {
                            note("Approval needed \(id): \(tool)\n\(Layout.wrap(text, width: env.width))\nexit 5 (needs approval, not waiting). Answer with: rick approve \(id)")
                            summary.exit = .needsApproval; summary.status = .needsApproval
                            return summary
                        }
                        prompt?.task.cancel()
                        prompt = (id, Task { await ask(id, text, risk) })
                    case .approvalResolved(let id, let decision, let by):
                        if decision == .deny { summary.denied = true }
                        if prompt?.id == id { prompt?.task.cancel(); prompt = nil }
                        note("answered from \(by.rawValue)")
                    case .turnStats(let rounds, let limit, let usage): summary.rounds = rounds; summary.limit = limit; summary.usage = usage ?? TurnUsage()
                    case .outcome(let kind, let detail): summary.verdict = kind; summary.verdictDetail = detail; if let detail { note("\(kind.rawValue): \(detail)") }
                    case .turnEnded(let status, let outcome):
                        summary.status = status; summary.outcome = outcome
                        finish(&summary, printed)
                        return summary
                    default: break
                    }
                }
            } catch ClientError.overrun {
                continue
            } catch {
                if Task.isCancelled { return await interrupt(summary) }
                note("The engine stopped. The task resumes when Rick restarts: rick resume \(taskID)")
                summary.exit = .engineDown
                return summary
            }
            if Task.isCancelled { return await interrupt(summary) }
        }
    }

    private func finish(_ summary: inout RunSummary, _ printed: String) {
        if output == .human, !printed.isEmpty, !printed.hasSuffix("\n") { env.out("\n") }
        if let failure = summary.failure, output == .human { env.err(failure + "\n") }
        if summary.status == .waiting { note("Waiting. The task continues by itself when its wait ends. See: rick waits") }
        summary.exit = switch summary.status {
        case .cancelled: .stopped
        case .waiting: .completed
        case .failed: summary.outcome == .modelUnavailable || summary.modelFailure != nil ? .modelUnavailable : summary.outcome == .limitReached ? (summary.limit == .wallClock ? .timeout : .budget) : .failed
        case .completed: summary.limit.map { $0 == .wallClock ? .timeout : .budget } ?? (summary.denied ? (unattended ? .needsApproval : .denied) : summary.verdict == .needsUser ? .needsUser : .completed)
        case .needsInput: .needsUser
        default: .failed
        }
    }

    private func interrupt(_ summary: RunSummary) async -> RunSummary {
        var summary = summary
        env.err("Stopping task \(taskID)...\n")
        await Task { [client, taskID] in
            _ = try? await client.request(.stop(task: taskID))
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if case .task(let record)? = try? await client.request(.task(id: taskID)), !record.status.isWorking { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }.value
        summary.exit = .interrupted; summary.status = .cancelled
        return summary
    }

    private func show(_ printed: inout String, _ text: String) {
        guard output == .human else { return }
        if text.hasPrefix(printed) { env.out(String(text.dropFirst(printed.count))) } else { env.out("\n" + text) }
        printed = text
    }

    private func note(_ text: String) { if output == .human { env.err(text + "\n") } }

    private func ask(_ id: String, _ text: String, _ risk: Risk) async {
        env.err("Approval needed \(id)\n\(Layout.paint(Layout.wrap(text, width: env.width), "1", env.color))\nrisk: \(risk.rawValue). The Notch and other surfaces can answer too; first answer wins.\n")
        guard env.interactive else { env.err("Waiting for an answer. Use: rick approve \(id)\n"); return }
        env.err("Allow? [y/n] ")
        guard let answer = await env.readLine() else { return }
        let decision: ApprovalDecision = ["y", "yes"].contains(answer.trimmingCharacters(in: .whitespaces).lowercased()) ? .allowOnce : .deny
        if case .answered(false)? = try? await client.request(.approve(id: id, decision: decision, surface: env.surface)) { env.err("stale: \(id) was answered elsewhere first\n") }
    }
}
