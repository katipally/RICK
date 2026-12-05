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
        let chatTurn = (job.source == .notch || job.source == .voice) && job.channel == .notch
        if chatTurn { sharedContext = nil }
        await keysReady()
        refreshModelStatus()
        if let blocker = modelBlocker { throw ChatError.unavailable(blocker.noted().message) }
        skillReviewer.cancel()
        let corrected = job.source.isPersonsOwnRequest && !job.content.contains(where: { if case .mention = $0 { true } else { false } })
            && SkillReview.isCorrection(job.userWords, after: job.history.last(where: { $0.role == .assistant })?.plainText)
        // Counted before this turn's recall notes what it shows, so the miss lands on the lessons the corrected reply had.
        if corrected, let conversation = job.conversation {
            await lessons.noteCorrected(conversation: conversation)
            skillReviewer.noteCorrection(job.userWords, in: conversation)
        }
        let local = deferredModel()
        let skill = try pickedSkill(named: job.skill)
        let role = WorkerRole(id: job.role)
        let readOnly = DesktopRequestPolicy.requiresReadOnly(job.userWords) || role?.readOnly == true
        // Connects the skill's MCP servers; a read-only turn never calls them.
        var plan: SkillMCPPlan?
        if !readOnly, let skill, !skill.mcp.isEmpty { plan = await mcp.prepare(skill.mcp) }
        // A greeting or a plain question never reads the screen: nothing is captured and no front-window line rides the turn, so the model has nothing to narrate. A tour of the screen always does.
        let glanceOn = chatTurn && settingsFile.value.frontContext
            && (job.explain || TurnIntent.mayNeedScreen(.init(job.intentWords ?? job.userWords), history: job.history, desktop: readOnly || skill != nil || plan != nil, apps: .init(runningAppNames())))
        var front = "", frontApp = ""
        if glanceOn {
            let line = if let held = job.front { held } else { await frontLine() }
            frontApp = FrontSnapshot.Shared(line: line).app
            front = line
        }
        let pending = job.source.isChat ? backgroundTasks.openQuestion(in: job.conversation).map(TurnContext.pendingQuestionNote) ?? "" : ""
        // The person's own "remember", "from now on", "call me" or "forget" is done here, before the model reads it, so it never hangs on the model calling a tool.
        var captured = ""
        if job.source.isPersonsOwnRequest, let id = job.messageID, let store = toolSystem.memory {
            let writer = MemoryWriter(path: .tool, messageID: id, surface: job.channel == .notch ? job.source.rawValue : job.channel.rawValue)
            captured = await MemoryCapture.apply(job.userWords, to: store, writer: writer, device: "Mac") ?? ""
        }
        let context = [RickTools.nowLine(now: .now, calendar: toolSystem.calendar), captured, front, job.source == .voice ? Self.dictatedNote : "", job.source == .task ? Self.backgroundNote : "", role?.prompt ?? "", pending, job.thread?.note ?? "", job.pinnedNotes ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
        let building = Perf.begin(.turnKit)
        let chosen = router(choice: job.model)
        let capabilities = await chosen.capabilities(local: local.backend.contextSize, localSeesImages: local.seesImages)
        let ledger = if job.source.delegates { await taskStore.inFlight(waits: waitStore, contextTokens: capabilities?.window ?? local.backend.contextSize) } else { "" }
        let kit = await turnKit(source: job.source, local: local.backend, localSeesImages: local.seesImages, model: job.model, window: capabilities?.window, chatOnly: capabilities?.canUseTools == false, messages: job.history + [NeutralMessage(role: .user, content: job.content)], turnContext: context,
                                userWords: job.userWords, intentWords: job.intentWords, taskID: job.taskID, conversation: job.conversation, readOnly: readOnly, waits: waitStore, skill: skill, plan: plan, chatNote: job.chatNote, foldSummary: job.foldSummary, pinned: job.pinned, role: role, front: frontApp, ledger: ledger, reactTo: job.messageID, watchReport: job.watchReport)
        Perf.end(building)
        turnMemory.note(kit.memory, for: job.taskID)
        var request = kit.request
        var sent: NeutralMessage?
        request.budget = job.budget ?? request.budget
        if job.lengthens { request.lengthens = true }
        request.haltsOnLoop = job.source.haltsOnLoop
        // Work nobody watches gets the tighter run limit: a task or a watch.
        let limits = settingsFile.value, unwatched = job.source.reportsBack
        // A chat turn stops at the monthly spending limit, unless Continue let this one past it; background work is held at 80 percent where it starts.
        let pastLimit = chatTurn && spendPass
        if pastLimit { spendPass = false }
        // A long job's turns share one allowance: what its earlier turns spent is gone for this one.
        request.allowance = TokenAllowance(turn: max(0, (unwatched ? limits.unattendedUsageLimit : limits.turnUsageLimit) - job.spentBefore), day: limits.dailyUsageLimit, ledger: usage,
                                           monthly: chatTurn && !pastLimit ? (ledger: spend, cap: limits.spendMonthlyCap) : nil)
        if glanceOn, let glance = job.glance, !request.messages.isEmpty {
            let shown = capabilities?.vision == true ? Self.attaching(glance, to: request, controls: job.glanceControls, explain: job.explain) : Self.noting(TurnContext.glanceUnsentNote, in: request)
            request = shown
            sent = shown.messages.last.map { var message = $0; message.context = shown.turnContext; return message }
        }
        let pictured = glanceOn && job.glance != nil && capabilities?.vision == true
        if chatTurn, !front.isEmpty || pictured { sharedContext = SharedContext(shared: FrontSnapshot.Shared(line: front), picture: pictured) }
        let review: @Sendable (SkillReview.Turn) async -> Void = { [self, remote = kit.remote] turn in
            guard let backend = await remote(), (try? await SideModel.admits(backend)) != nil else { return }
            await skillReviewer.schedule(turn, end: turn.end, backend: backend, corrected: corrected)
        }
        let learn: @Sendable (TurnEnding) async -> Void = { [routes = routes, plan = kit.plan, offered = kit.routes, lessons = lessons, skillReviewer = skillReviewer] ending in
            routes.ended(ending.end, plan: plan, offered: offered, goal: ending.goal)
            await skillReviewer.retrospect(ending, plan: plan, lessons: lessons)
        }
        let cleanup: @Sendable () async -> Void = { kit.rememberLoadedTools(); await kit.computer.finish() }
        if capabilities?.canUseTools == false, job.resuming != nil || role?.claimsComputer == true {
            throw ChatError.unavailable(ModelFailure.capabilityMissing(model: chosen.selection?.name ?? modelName, String(localized: "use tools")).noted().message)
        }
        // A saved worker task is carried on from its checkpoint with the selected model.
        if let id = job.resuming {
            return PreparedTurn(model: kit.computer.modelForResumingTask(id), request: request, context: kit.request.turnContext, cleanup: cleanup, reviewed: review, question: kit.question)
        }
        // A crew's Mac helper is one desktop worker run: its own checks and limits, on the task the crew made for it.
        if role?.claimsComputer == true, let id = job.taskID {
            return PreparedTurn(model: kit.computer.modelForCrewWorker(id, goal: job.prompt), request: request, context: kit.request.turnContext, cleanup: cleanup, reviewed: review, question: kit.question)
        }
        let tools = kit.tools, steer = job.steer, trace = kit.trace
        let chatOnly = capabilities?.chatOnlyNotice
        // No one waits between a background task's, a watch's or a crew helper's rounds, so a long cache write would not pay for itself.
        let machinePaced = [.task, .watch, .mcp].contains(job.source) || role != nil
        let routing = Perf.begin(.turnRoute)
        let route = await routed(request, local: local.backend, choice: job.model, machinePaced: machinePaced, quickReasoning: job.source == .voice, notices: chatOnly.map { [$0] } ?? []) {
            FoundationChatModel(backend: $0, tools: chatOnly == nil ? RecoveringTools.wrap(tools) : [], trace: trace, steer: steer)
        }
        Perf.end(routing)
        return PreparedTurn(model: route.model, request: route.request, context: kit.request.turnContext, sent: sent, cleanup: cleanup, reviewed: review, question: kit.question, learned: learn)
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

    /// `request` with the glance as the last image of its last message, and the notes that say it is Rick's own view and not the user's attachment, how to point at it, and, when there are
    /// some, which controls it holds. The notes ride the turn's context, so the cached system prompt is the same for every turn.
    static func attaching(_ glance: ImageSource, to request: ModelRequest, controls: String? = nil, explain: Bool = false) -> ModelRequest {
        var request = request
        request.messages[request.messages.count - 1].content.append(.image(glance))
        let notes = [glanceNote, TurnContext.showTellNote] + (explain ? [TurnContext.explainNote] : []) + (controls.map { [TurnContext.controlsBlock($0)] } ?? [])
        return notes.reduce(request) { noting($1, in: $0) }
    }

    static func noting(_ line: String, in request: ModelRequest) -> ModelRequest {
        var request = request
        request.turnContext += (request.turnContext.isEmpty ? "" : "\n") + line
        return request
    }

    static let glanceNote = TurnContext.glanceNote

    static let dictatedNote = "This request was dictated and may be misheard; if a wrong guess would matter, ask instead of guessing."

    private static let backgroundNote = "You run in the background for a user who is chatting. No one sees your steps. Finish with a short report. If you truly need an answer, call ask_user."
}
