import FoundationModels
import RChat
import RComputer
import RCore
import REngine
import RHome
import RMCP
import RModels
import RStore
import RTools

extension RickCore {
    /// The skill a message picked, or nil when it picked none. A skill that is off or gone is an error the person reads, not a message sent without it.
    func pickedSkill(named name: String?) throws -> RickSkill? {
        guard let name else { return nil }
        guard let skill = enabledSkills.first(where: { $0.name == name }) else { throw ChatError.invalidRequest(String(localized: "Skill ‘\(name)’ is disabled or unavailable. Enable it in Settings.")) }
        return skill
    }

    /// The model, request and tools of one turn, for every surface. The runner calls it with the surface's job; the job's source is the only thing that differs the result.
    func prepareTurn(_ job: TurnJob) async throws -> PreparedTurn {
        let span = Perf.begin(.turnPrep)
        defer { Perf.end(span, "source=\(job.source)") }
        refreshModelStatus()
        guard canChat else { throw ChatError.unavailable(modelStatus.detail) }
        skillReviewer.cancel()
        let local = deferredModel()
        let skill = try pickedSkill(named: job.skill)
        let role = WorkerRole(id: job.role)
        let readOnly = DesktopRequestPolicy.requiresReadOnly(job.userWords) || role?.readOnly == true
        // Connects the skill's MCP servers; a read-only turn never calls them.
        var plan: SkillMCPPlan?
        if !readOnly, let skill, !skill.mcp.isEmpty { plan = await mcp.prepare(skill.mcp) }
        let slot: AuxSlot? = job.source == .voice ? .voice : nil
        // A greeting or a plain question never reads the screen: nothing is captured and no front-window line rides the turn, so the model has nothing to narrate.
        let glanceOn = (job.source == .notch || job.source == .voice) && settingsFile.value.frontContext
            && TurnIntent.mayNeedScreen(.init(job.intentWords ?? job.userWords), history: job.history, desktop: readOnly || skill != nil || plan != nil, apps: .init(runningAppNames()))
        var front = "", frontApp = ""
        if glanceOn {
            let line = if let held = job.front { held } else { await frontLine() }
            frontApp = String(line.dropFirst("Front app now: ".count).prefix { $0 != "," && $0 != "(" })
            front = line
        }
        let context = [RickTools.nowLine(now: .now, calendar: toolSystem.calendar), front, job.source == .task ? Self.backgroundNote : "", role?.prompt ?? "", job.report ?? "", job.pinnedNotes ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
        let building = Perf.begin(.turnKit)
        let kit = await turnKit(source: job.source, local: local.backend, localSeesImages: local.seesImages, model: job.model, messages: job.history + [NeutralMessage(role: .user, content: job.content)], turnContext: context,
                                userWords: job.userWords, intentWords: job.intentWords, taskID: job.taskID, conversation: job.conversation, readOnly: readOnly, waits: waitStore, skill: skill, plan: plan, memory: job.memory, chatNote: job.chatNote, foldSummary: job.foldSummary, pinned: job.pinned, role: role, front: frontApp)
        Perf.end(building)
        turnMemory.note(kit.memory, for: job.taskID)
        var request = kit.request
        var sent: NeutralMessage?
        request.budget = job.budget ?? request.budget
        request.haltsOnLoop = job.source.haltsOnLoop
        if glanceOn, let glance = job.glance, !request.messages.isEmpty {
            let withPicture = Self.attaching(glance, to: request)
            if pictureKeepsRoute(withPicture, local: local.backend, localSeesImages: local.seesImages, choice: job.model, slot: slot) {
                request = withPicture
                sent = withPicture.messages.last.map { var message = $0; message.context = withPicture.turnContext; return message }
            }
        }
        let review: @Sendable (SkillReview.Turn) async -> Void = { [self, remote = kit.remote] turn in
            guard let backend = await reviewBackend(remote: remote, local: local.backend) else { return }
            await skillReviewer.schedule(turn, end: .complete, backend: backend)
        }
        let learn: @Sendable (ReplyEnd, String?) async -> Void = { [routes = routes, plan = kit.plan, offered = kit.routes] end, goal in
            routes.ended(end, plan: plan, offered: offered, goal: goal) { SensitiveApps.covers(bundleID: $0, name: $0) }
        }
        let cleanup: @Sendable () async -> Void = { await kit.computer.finish() }
        // A saved worker task is carried on from its checkpoint, whatever the route.
        if let id = job.resuming {
            return PreparedTurn(model: kit.computer.modelForResumingTask(id), request: request, context: kit.request.turnContext, memory: kit.memory, cleanup: cleanup, reviewed: review, question: kit.question)
        }
        // A crew's Mac helper is one desktop worker run: its own checks and limits, on the task the crew made for it.
        if role?.claimsComputer == true, let id = job.taskID {
            return PreparedTurn(model: kit.computer.modelForCrewWorker(id, goal: job.prompt), request: request, context: kit.request.turnContext, memory: kit.memory, cleanup: cleanup, reviewed: review, question: kit.question)
        }
        let fits = kit.fits, steer = job.steer, trace = kit.trace
        let helped = helpers(local: local.backend, localSeesImages: local.seesImages, choice: job.model)
        let withheld = summaryWithheld(request, local: local.backend, localSeesImages: local.seesImages, choice: job.model, slot: slot)
        // No one waits between a background task's, a routine's or a crew helper's rounds, so a long cache write would not pay for itself.
        let machinePaced = [.task, .routine, .mcp].contains(job.source) || role != nil
        let routing = Perf.begin(.turnRoute)
        let route = await routed(request, local: local.backend, localSeesImages: local.seesImages, choice: job.model, slot: slot, machinePaced: machinePaced, adapt: fits.adapt) {
            FoundationChatModel(backend: $0, tools: RecoveringTools.wrap(fits.fit(window: $0.contextSize).tools), trace: trace, steer: steer, summarizer: { await helped(false) }, summaryWithholds: withheld)
        }
        Perf.end(routing)
        let model = AnswerNoted(base: route.model) { [self, routed = route.model] in await answer(of: routed, local: local.backend) }
        return PreparedTurn(model: model, request: route.request, context: kit.request.turnContext, memory: kit.memory, sent: sent, cleanup: cleanup, reviewed: review, question: kit.question, learned: learn)
    }

    /// The names of the apps running now, Rick excluded, so a message that names one reads as work in it. O(apps).
    private func runningAppNames() -> [String] {
        toolSystem.workspace.runningApps().filter { $0.pid != toolSystem.ownPID }.map(\.name)
    }

    /// The front app's line for a typed turn: the one read when the panel opened or the composer took focus if it is still the app in front, else a read now.
    private func frontLine() async -> String {
        let span = Perf.begin(.turnFront)
        defer { Perf.end(span) }
        if let read = frontRead, read.pid == FrontSnapshot.frontPID, .now - read.at < Self.frontFresh { return await read.line.value }
        return await FrontSnapshot.current()?.line ?? ""
    }

    /// `request` with the glance as the last image of its last message, and the note that says it is Rick's own view and not the user's attachment.
    static func attaching(_ glance: ImageSource, to request: ModelRequest) -> ModelRequest {
        var request = request
        request.messages[request.messages.count - 1].content.append(.image(glance))
        request.turnContext += (request.turnContext.isEmpty ? "" : "\n") + glanceNote
        return request
    }

    static let glanceNote = TurnContext.glanceNote

    private static let backgroundNote = "You run in the background for a user who is chatting. No one sees your steps. Finish with a short report. If you truly need an answer, call ask_user."
}

/// Writes the model that answers into the turn once it is known, and again if a fallback changes it, as `recordAnswer` does for a chat message.
private struct AnswerNoted: ChatModel {
    let base: any ChatModel
    let answer: @Sendable () async -> (model: String, provider: String)?

    func finished() async { await base.finished() }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var noted: (model: String, provider: String)?
                func note() async {
                    guard let now = await answer(), now != noted ?? ("", "") else { return }
                    noted = now
                    continuation.yield(.answered(model: now.model, provider: now.provider))
                }
                do {
                    for try await event in base.stream(request) { await note(); continuation.yield(event) }
                    await note()
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
