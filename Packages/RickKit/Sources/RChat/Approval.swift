import Foundation
import RHome
import os

public struct ApprovalRequest: Sendable, Equatable {
    public var tool: String
    public var action: String
    public var summary: String
    public var risk: Risk
    /// How a card labels the risk when that is lower than `risk`, for a call whose own classifier knows more. Policy, arming and the audit still follow `risk`.
    public var shownRisk: Risk?
    /// A change inside the user's workspace that the undo journal covers. The only kind of write that needs no prompt.
    public var inWorkspace: Bool
    /// Narrows a remembered answer, for example to one website. Nil remembers the action everywhere.
    public var scope: String?
    /// Always asked and never auto-allowed or remembered: neither the approval mode nor an "Always allow" answer applies, so a surface should not offer one.
    public var askEveryTime: Bool
    /// One of the few things that ask even on Auto and under "Let Rick act freely": a payment, a password manager or bank, a bulk delete outside the workspace, quitting an app with unsaved work.
    /// It implies `askEveryTime`, and an unattended run declines it. The summary says which.
    public var alwaysAsk: Bool
    public var taskID: TaskID?
    /// The task a sub-agent's request belongs to, kept when `taskID` is rewritten to the sub-agent's own.
    public var parentTaskID: TaskID?
    /// What the person calls the task, for a card shown away from its chat.
    public var taskLabel: String?
    /// Who asked: the chat, a task, or an external agent's name.
    public var caller: String
    /// The routine whose run asked, set by the approver from the run it knows.
    public var routineID: String?
    public var badge: Risk { shownRisk ?? risk }
    /// `tool.action`, then `#risk` unless it is a reversible write, then `@scope`. The risk is the classified one a card shows, so an answer about a harmless call never covers a dangerous one under the same name.
    public var key: String { "\(tool).\(action)" + (badge == .reversibleWrite ? "" : "#" + badge.rawValue) + (scope.map { "@" + $0 } ?? "") }

    public init(tool: String, action: String, summary: String, risk: Risk = .system, inWorkspace: Bool = false, scope: String? = nil, askEveryTime: Bool = false, alwaysAsk: Bool = false, taskID: TaskID? = nil, caller: String = "chat", taskLabel: String? = nil, parentTaskID: TaskID? = nil, routineID: String? = nil, shownRisk: Risk? = nil) {
        self.routineID = routineID; self.shownRisk = shownRisk
        self.tool = tool; self.action = action; self.summary = summary; self.risk = risk; self.inWorkspace = inWorkspace
        self.scope = scope; self.askEveryTime = askEveryTime || alwaysAsk; self.alwaysAsk = alwaysAsk; self.taskID = taskID; self.caller = caller; self.taskLabel = taskLabel; self.parentTaskID = parentTaskID
    }
}

/// A saved `alwaysAllow` key taken apart for Settings. A hand-written key that does not follow `ApprovalRequest.key` still lists, with whatever parts it has.
public struct RememberedPermission: Identifiable, Equatable, Sendable {
    public let key: String
    public let tool: String
    public let action: String
    public let risk: Risk?
    public let scope: String?
    public var id: String { key }
    /// What the permission is for, for example "Click in browser" or "Call MCP tool".
    public var title: String { ApprovalGrant.plainName(tool: tool, action: action) }

    public init(key: String) {
        self.key = key
        let at = key.firstIndex(of: "@")
        scope = at.map { String(key[key.index(after: $0)...]) }
        let head = key[..<(at ?? key.endIndex)]
        let hash = head.firstIndex(of: "#")
        risk = hash.flatMap { Risk(rawValue: String(head[head.index(after: $0)...])) }
        let name = head[..<(hash ?? head.endIndex)]
        let dot = name.firstIndex(of: ".")
        tool = String(name[..<(dot ?? name.endIndex)])
        action = dot.map { String(name[name.index(after: $0)...]) } ?? ""
    }
}

/// Limits what "Always allow" covers for an approval asked through a closure that carries only a message, such as one app or one MCP server.
/// The asker sets it around the call, and `Approver.approval` reads it.
/// The one-time question that every caller of one `Approver` shares, so parallel calls, chats and tasks raise a single card. `id` tells a question from the one that replaced it.
@MainActor
public final class SharedQuestion {
    public var current: (id: UUID, task: Task<Void, any Error>)?
    public init() {}
}

public enum ApprovalScope {
    @TaskLocal public static var current: String?
    /// Set around a closure-style approval that must ask even on Auto, which `Approver.approval` reads.
    @TaskLocal public static var alwaysAsk = false
    /// Set around an MCP call whose server says it only reads and that Rick's own checks found harmless: `Approver.approval` shows no card for it, but still runs the Sentinel check and writes the decision to the audit log.
    @TaskLocal public static var readOnlyServerClaim = false
    /// Set by the turn around a call "Let Rick act freely" must not stand in for: a send to someone the person did not name, or, after the turn read outside content, a call whose destination they did not name.
    @TaskLocal static var outsidePass = false
    /// Set by the turn around a call that reaches a web address its trust ledger cannot vouch for, to the whole address, which the tool's card must show and always ask about.
    @TaskLocal public static var unvouched: String?
    /// Set by the turn around a fetch vouched for only by a host the person typed: a redirect from it to another site is stopped, since an open redirect would pass on what the path held.
    @TaskLocal public static var hostOnly = false
    /// Set only by `TurnLoop.invoke`, around a call its trust ledger checked. "Let Rick act freely" covers nothing else (`OutsideCall`).
    @TaskLocal static var turnChecked = false
}

/// Shows a request and returns the user's answer. The app supplies one; swap it to change how approvals look.
public protocol ApprovalPresenter: Sendable {
    @MainActor func present(_ request: ApprovalRequest) async -> ApprovalDecision
}

public struct PendingApproval: Sendable, Equatable, Identifiable {
    public let id: String
    public let request: ApprovalRequest
    public let expiresAt: Date
}

/// What `answer` tells a surface. A second answer to the same approval, or one to an approval that timed out, is stale.
public enum AnswerResult: Sendable, Equatable { case accepted, staleApproval }

/// Proof that an action was allowed. `finish` closes its audit trail.
public struct Authorization: Sendable {
    let request: ApprovalRequest
    let ref: Int64?
}

/// Whether the person let Rick act without asking until Rick quits. Never saved: a new launch starts at `notAsked`.
public enum SessionPass: Sendable, Equatable { case notAsked, granted, declined }

/// A plain yes/no question put to the user, answered on the main actor.
public typealias ApprovalPrompt = @MainActor @Sendable (String) async -> Bool

/// The single gate for every action that changes data or has side effects. Policy decides, surfaces answer, the first answer wins,
/// and nothing runs unless the decision is on the audit log.
@MainActor
public final class Approver {
    private struct Waiting {
        let request: ApprovalRequest
        let expiresAt: Date
        let continuation: CheckedContinuation<(ApprovalDecision, Surface), Never>
        let helpers: [Task<Void, Never>]
    }
    let settings: ConfigFile<RickSettings>
    /// In memory only. `authorize` offers it once the person has approved `passOfferAfter` cards this launch, never on a card that asks every time, is destructive or that the pass would not cover, and once granted lets through what `passCovers` allows.
    public private(set) var sessionPass = SessionPass.notAsked
    public static let passOfferAfter = 3
    private var approvedCards = 0
    private let passQuestion = SharedQuestion()
    public static let passTool = "session"
    private let presenter: any ApprovalPresenter
    private let audit: (any AuditLogging)?
    private let tasks: (any TaskStoring)?
    private let timeout: Duration
    private var waiting: [String: Waiting] = [:]
    private var observers: [@MainActor (Change) -> Void] = []
    private var unattended: Set<TaskID> = []
    private var refused: [TaskID: [String]] = [:]
    private var refusedGrants: [TaskID: [BlockedGrant]] = [:]
    /// A routine's run and what the routine may already do; `save` writes a grant given during the run onto the routine.
    private struct BoundRoutine { let routine: String; let name: String?; var grants: [ApprovalGrant]; let save: @Sendable (ApprovalGrant) async -> Void }
    /// Unattended runs that wait for an answer instead of declining, and how long they wait. A card shows on this Mac and goes to the iPhone like any other; a timeout declines it.
    private var parking: [TaskID: Duration] = [:]
    private var routineRuns: [TaskID: BoundRoutine] = [:]
    private var taskGrants: [TaskID: [ApprovalGrant]] = [:]
    /// Each crew helper and the crew it belongs to, so a grant for "this task" on the crew covers every helper and a card shows under the crew.
    private var crewRoots: [TaskID: TaskID] = [:]
    /// Time-limited and standing grants by `tool.action`, so a request meets only the grants for its own action. Kept in `grantsURL` so they outlive a quit, and read from it on first use.
    private var granted: [String: [ApprovalGrant]] = [:]
    private var grantsURL: URL?
    private var grantsLoaded = false
    private let grantsFile = GrantsFile()
    /// Where an outward action that needed no card waits out its cancel window. Nil skips the window, as headless runs and tests do.
    public var cancelWindow: CancelWindow?

    /// Writes the grants file off the main actor. Writes go one after another, and one that a newer snapshot has overtaken is skipped.
    private final class GrantsFile: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (generation: 0, last: Task<Void, Never>?.none))

        func write(_ data: Data, to url: URL) {
            state.withLock { state in
                state.generation += 1
                let (mine, previous) = (state.generation, state.last)
                state.last = Task.detached(priority: .utility) { [state = self.state] in
                    await previous?.value
                    guard state.withLock({ $0.generation }) == mine else { return }
                    do { try data.write(to: url, options: .atomic) } catch { RickLog.error("Could not save approval grants: \(error.localizedDescription)") }
                }
            }
        }
    }

    public enum Change: Sendable, Equatable { case requested(PendingApproval), resolved(String) }

    /// `audit` nil leaves actions unlogged and is for tests only. An unanswered approval is denied after `timeout`. `sessionPass` is where a launch starts; only tests start elsewhere.
    public init(settings: ConfigFile<RickSettings>, presenter: any ApprovalPresenter, audit: (any AuditLogging)? = nil, tasks: (any TaskStoring)? = nil, timeout: Duration = .seconds(600), sessionPass: SessionPass = .notAsked) {
        self.sessionPass = sessionPass
        self.settings = settings; self.presenter = presenter; self.audit = audit; self.tasks = tasks; self.timeout = timeout
    }

    /// Marks a task that nobody watches, such as a routine or `rick run --unattended`. In `askOnce` mode its approvals, and those of the sub-agents it starts, are declined
    /// at once, and no standing "always allow" answers for it. In `auto` mode they are allowed like any other, except Sentinel's question about a new website, which is always declined.
    /// With `parkFor` the run parks on what it may not do without asking: the approval waits that long for an answer from the notch or an iPhone, and is declined when none comes. `askOnce` and `auto` apply as before.
    /// `keepingRefusals` carries what the task was refused into its next turn, so a long job's final report covers every turn.
    public func setUnattended(_ id: TaskID, _ on: Bool, parkFor: Duration? = nil, keepingRefusals: Bool = false) {
        if !keepingRefusals { refused[id] = nil; refusedGrants[id] = nil }
        if on { unattended.insert(id) } else { unattended.remove(id) }
        parking[id] = on ? parkFor : nil
    }

    /// Tells the approver which routine a task is running for, so the routine's own grants apply to it, attended or not. `save` stores a grant the person gives during the run.
    public func bindRoutine(_ id: TaskID, routine: String, name: String? = nil, grants: [ApprovalGrant], save: @escaping @Sendable (ApprovalGrant) async -> Void) {
        routineRuns[id] = BoundRoutine(routine: routine, name: name, grants: grants, save: save)
    }

    /// Tells the approver that `worker` is a helper of crew `root`: its requests are made as a sub-agent of the crew.
    public func bindCrew(_ worker: TaskID, root: TaskID) { crewRoots[worker] = root }

    /// The task is over for good: what was allowed only for it, its routine binding, and what it was refused, go. A task that only parks keeps them.
    public func endTask(_ id: TaskID) { taskGrants[id] = nil; routineRuns[id] = nil; parking[id] = nil; crewRoots[id] = nil; refused[id] = nil; refusedGrants[id] = nil }

    /// Keeps the time-limited and standing grants in `url` from now on. The file is read when a grant is first needed. A file that cannot be read starts empty.
    public func keepGrants(in url: URL) {
        grantsURL = url
        grantsLoaded = false
        granted = [:]
    }

    private func loadGrants() {
        guard !grantsLoaded else { return }
        grantsLoaded = true
        guard let url = grantsURL else { return }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let all = ((try? Data(contentsOf: url)).flatMap { try? decoder.decode([ApprovalGrant].self, from: $0) } ?? []).filter { $0.key != "computer.real" }
        let now = Date.now
        granted = Dictionary(grouping: all.filter { if case .until = $0.lifetime { $0.isLive(at: now) } else { false } }, by: \.key)
        if granted.values.reduce(0, { $0 + $1.count }) != all.count { saveGranted() }
    }

    /// The grants a single request could have been allowed by, for the run's routine: what an unattended run declined and the person may now allow for it. Skips what can never be granted.
    public func blockedGrants(of id: TaskID) -> [BlockedGrant] { refusedGrants[id] ?? [] }

    /// The routine a task runs for, if any.
    public func routine(of id: TaskID?) -> String? { id.flatMap { routineRuns[$0]?.routine } }

    /// Time-limited and standing grants that are still live, for a surface that lists them.
    public var standingGrants: [ApprovalGrant] {
        loadGrants()
        let now = Date.now
        for key in Array(granted.keys) { _ = standing(key, now: now) }
        return granted.values.flatMap { $0 }
    }

    public func revokeGrant(_ id: String) {
        loadGrants()
        for (key, bucket) in granted where bucket.contains(where: { $0.id == id }) {
            let rest = bucket.filter { $0.id != id }
            granted[key] = rest.isEmpty ? nil : rest
        }
        saveGranted()
    }

    /// The live grants for one `tool.action`, dropping the lapsed ones from it as they are met. O(grants for the key).
    private func standing(_ key: String, now: Date) -> [ApprovalGrant] {
        guard let bucket = granted[key] else { return [] }
        let live = bucket.filter { $0.isLive(at: now) }
        if live.count != bucket.count { granted[key] = live.isEmpty ? nil : live; saveGranted() }
        return live
    }

    private func saveGranted() {
        guard let url = grantsURL else { return }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        do { grantsFile.write(try encoder.encode(granted.values.flatMap { $0 }), to: url) } catch { RickLog.error("Could not save approval grants: \(error.localizedDescription)") }
    }

    private func byGrant(_ request: ApprovalRequest, unattended: Bool) -> Bool {
        !(request.risk == .reversibleWrite && request.inWorkspace) && !(!unattended && !request.askEveryTime && settings.value.alwaysAllow.contains(request.key)) && grantAllows(request)
    }

    /// The audit's "decided by", with the routine that asked: `grant:r_1a2b3c4d`.
    private func tagged(_ by: String, _ request: ApprovalRequest) -> Surface { Surface(rawValue: by + (request.routineID.map { ":" + $0 } ?? "")) }

    private func grantAllows(_ request: ApprovalRequest) -> Bool {
        guard request.isGrantable else { return false }
        let task = request.parentTaskID ?? request.taskID, now = Date.now
        loadGrants()
        func allows(_ pool: [ApprovalGrant]) -> Bool { pool.contains { $0.isLive(at: now) && $0.covers(request) } }
        return allows(standing(request.tool + "." + request.action, now: now)) || allows(task.flatMap { taskGrants[$0] } ?? []) || allows(task.flatMap { routineRuns[$0]?.grants } ?? [])
    }

    /// Keeps what a person allowed beyond this once, where its lifetime says: with the task, on the routine, or in the standing list.
    private func remember(_ decision: ApprovalDecision, for request: ApprovalRequest) async {
        let task = request.parentTaskID ?? request.taskID
        let lifetime: ApprovalGrant.Lifetime
        switch decision {
        case .allowTask: lifetime = .thisTask
        case .allowRoutine: lifetime = request.routineID.map(ApprovalGrant.Lifetime.thisRoutine) ?? .once
        case .allowHour: lifetime = .until(.now.addingTimeInterval(ApprovalGrant.hour))
        default: return
        }
        guard let grant = ApprovalGrant(for: request, lifetime: lifetime, source: "card") else { return }
        switch lifetime {
        case .thisTask: if let task { taskGrants[task, default: []].append(grant) }
        case .thisRoutine:
            guard let task, let bound = routineRuns[task] else { return }
            routineRuns[task]?.grants.append(grant)
            await bound.save(grant)
        case .until:
            loadGrants()
            granted[grant.key, default: []].removeAll { $0.id == grant.id }
            granted[grant.key, default: []].append(grant)
            saveGranted()
        case .once, .always: break
        }
    }

    /// What an unattended task asked for and was declined, as one line each in the order asked, until it ends.
    public func refusals(of id: TaskID) -> [String] { refused[id] ?? [] }

    func isUnattended(_ id: TaskID?) -> Bool { id.map(unattended.contains) ?? false }

    /// Bundle IDs the user added in Settings for computer use to ask about every time.
    public var sensitiveApps: [String] { settings.value.sensitiveApps }

    /// Whether "Let Rick control apps" is on.
    public var appControl: Bool { settings.value.appControl }

    /// Ends "Let Rick act freely": the next action that needs a card asks for it again. A "Not now" stays until Rick quits, so Stop Everything does not bring the question back.
    public func endSessionPass() { if sessionPass == .granted { sessionPass = .notAsked } }

    /// Approvals nobody has answered yet, oldest first, for a surface that joins late.
    public var pending: [PendingApproval] {
        waiting.map { PendingApproval(id: $0.key, request: $0.value.request, expiresAt: $0.value.expiresAt) }.sorted { ($0.expiresAt, $0.id) < ($1.expiresAt, $1.id) }
    }

    /// Tells `handler` when an approval starts waiting and when it is answered, so a surface can follow along without polling.
    public func observe(_ handler: @escaping @MainActor (Change) -> Void) { observers.append(handler) }

    /// Answers one approval from any surface. O(1). Only the first answer counts. `alwaysAllow` and a scoped answer mean allow once when the answer was spoken.
    @discardableResult
    public func answer(_ id: String, _ decision: ApprovalDecision, by surface: Surface) -> AnswerResult {
        guard let entry = waiting.removeValue(forKey: id) else { return .staleApproval }
        entry.helpers.forEach { $0.cancel() }
        entry.continuation.resume(returning: (Self.settled(decision, for: entry.request, by: surface), surface))
        observers.forEach { $0(.resolved(id)) }
        return .accepted
    }

    /// `alwaysAllow` and the scoped answers mean allow once when the answer was spoken, and a scope the request does not offer means once too.
    private static func settled(_ decision: ApprovalDecision, for request: ApprovalRequest, by surface: Surface) -> ApprovalDecision {
        switch decision {
        case .allowOnce, .deny: decision
        case .allowTask, .allowRoutine, .allowHour, .alwaysAllow: surface.isSpoken || !request.scopes.contains(decision) ? .allowOnce : decision
        }
    }

    /// Auto covers the app-control cards too, since "Let Rick control apps" is the switch for those. Every other ask-every-time card (settings, routines, delegation) still shows, and so does an `alwaysAsk` one.
    private func isAuto(_ request: ApprovalRequest) -> Bool { settings.value.approvalMode == .auto && !request.alwaysAsk && (!request.askEveryTime || Self.appControlTools.contains(request.tool)) }

    private static let appControlTools: Set<String> = ["computer", "apps"]

    /// The tools that change how Rick itself runs: settings, models, connections, routines, memory and delegation.
    private static let selfConfigTools: Set<String> = ["settings", "models", "connections", "schedule", "memory", "memory_edit", "task", "agents"]

    /// The session pass covers every card but an `alwaysAsk` one, an ask-every-time one that edits Rick itself, one the turn's trust ledger keeps outside it (`ApprovalScope.outsidePass`),
    /// and one that no turn's ledger checked (`ApprovalScope.turnChecked`, see `OutsideCall`).
    private func passCovers(_ request: ApprovalRequest) -> Bool { sessionPass == .granted && !request.alwaysAsk && !(request.askEveryTime && Self.selfConfigTools.contains(request.tool)) && ApprovalScope.turnChecked && !ApprovalScope.outsidePass }

    private func allowsWithoutCard(_ request: ApprovalRequest, unattended: Bool) -> Bool {
        !request.alwaysAsk && ((request.risk == .reversibleWrite && request.inWorkspace) || isAuto(request) || (!unattended && !request.askEveryTime && settings.value.alwaysAllow.contains(request.key)) || grantAllows(request))
    }

    /// Whether `authorize` would let `request` through now without showing a card, as `authorize` decides it but with no effect: nothing is logged, shown or saved.
    /// A request that would be declined at once, because the run is unattended, also answers false.
    public func allowsWithoutCard(_ request: ApprovalRequest) -> Bool {
        allowsWithoutCard(request, unattended: isUnattended(request.taskID)) || passCovers(request)
    }

    /// The one card that stands for every card of a launch. Callers that arrive while it is open wait on it, and the answer is kept in `sessionPass` by `authorize`.
    /// Stop, a timeout and a refused audit write leave it `notAsked`, so the person is asked again.
    private func askSessionPass(for taskID: TaskID?) async throws {
        if let shared = passQuestion.current { return try await shared.task.value }
        let asked = SubAgentContext.detached { Task<Void, any Error> { @MainActor in
            _ = try? await self.authorize(ApprovalRequest(tool: Approver.passTool, action: "pass", summary: String(localized: "Let Rick act freely until you quit Rick?\nRick won't ask again for what it does, including deleting and sending, until you quit Rick. It still asks before sending to anyone you did not name, and once it has read a web page, mail or other outside content, for as long as that content is in the conversation, it asks before every action except one that reaches only people and places you named. Payments, password managers, banks, bulk deletes outside your workspace, quitting apps with unsaved work and changes to Rick's own settings, routines and delegation still ask, and so do memory changes while outside content is in the conversation. You can end this anytime from the menu bar.", bundle: .module, comment: "Approval card asking once per launch whether Rick may stop asking"), risk: .system, askEveryTime: true, taskID: taskID, shownRisk: .reversibleWrite))
        } }
        let id = UUID()
        passQuestion.current = (id, asked)
        defer { if passQuestion.current?.id == id { passQuestion.current = nil } }
        try await withTaskCancellationHandler { try await asked.value } onCancel: { asked.cancel() }
    }

    /// Returns when the action may run; throws `ChatError.declined` otherwise, and when the audit log cannot take the decision.
    @discardableResult
    public func authorize(_ request: ApprovalRequest) async throws -> Authorization {
        try Task.checkCancellation()
        var request = request
        let parent = request.taskID, nobodyHere = parent.map(unattended.contains) ?? false
        if request.caller == "task", request.taskLabel == nil, let owner = parent, let record = try? await tasks?.task(owner), record.origin == TaskRecord.backgroundOrigin { request.taskLabel = String(record.goal.prefix(60)) }
        if let child = SubAgentContext.taskID { request.parentTaskID = parent; request.taskID = child; request.caller = "subagent" }
        if let helper = request.parentTaskID ?? request.taskID, let root = crewRoots[helper] { request.parentTaskID = root; request.caller = "subagent" }
        request.routineID = routine(of: parent)
        if request.taskLabel == nil, let parent, let name = routineRuns[parent]?.name { request.taskLabel = name }
        if let reason = Hardline.violation(tool: request.tool, text: request.summary) {
            await log(request, .refused, by: .policy)
            throw ChatError.declined("Blocked: Rick never does this (\(reason)). Nothing was changed.")
        }
        let auto = isAuto(request)
        if allowsWithoutCard(request, unattended: nobodyHere) {
            try await holdForCancel(request, nobodyHere: nobodyHere)
            let ref = try await record(request, .allowed, by: auto ? .auto : byGrant(request, unattended: nobodyHere) ? tagged("grant", request) : .policy)
            try await markOutward(request)
            return Authorization(request: request, ref: ref)
        }
        if sessionPass == .notAsked, !nobodyHere, request.tool != Self.passTool, approvedCards >= Self.passOfferAfter, !request.askEveryTime, request.risk != .destructive, ApprovalScope.turnChecked, !ApprovalScope.outsidePass { try await askSessionPass(for: request.taskID) }
        if request.tool != Self.passTool, passCovers(request) {
            try await holdForCancel(request, nobodyHere: nobodyHere)
            let ref = try await record(request, .allowed, by: .sessionPass)
            try await markOutward(request)
            return Authorization(request: request, ref: ref)
        }
        let parked = nobodyHere ? parent.flatMap { parking[$0] } : nil
        let wait = parked ?? timeout
        let id = Self.newID()
        let expiresAt = Date.now.addingTimeInterval(Double(wait.components.seconds))
        let requested = RickEvent.approvalRequested(id: id, tool: request.tool, action: request.action, summary: request.summary, risk: request.risk, expiresAt: expiresAt)
        if nobodyHere, parked == nil {
            var shown = request
            shown.taskID = parent
            await emit(shown, requested)
            await emit(shown, .approvalResolved(id: id, decision: .deny, by: .policy))
            await log(request, .denied, by: tagged("policy", request))
            refuse(request, of: parent)
            throw ChatError.declined("No one is here to answer, because this run is unattended, so it was declined. Nothing was changed. Do not retry unless asked.")
        }
        RickLog.info("Approval \(id, privacy: .public) is waiting for \(request.tool, privacy: .public).\(request.action, privacy: .public) from \(request.caller, privacy: .public) and expires in \(wait.components.seconds) s")
        let clock = TurnClock.current
        clock?.pause()
        var announced: Task<Void, Never>?
        let answered: (ApprovalDecision, Surface) = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<(ApprovalDecision, Surface), Never>) in
                // The approval is answerable before anyone is told of it, so an answer that follows the event at once cannot arrive too early.
                announced = Task { await emit(request, requested, status: .needsApproval) }
                guard !Task.isCancelled else { continuation.resume(returning: (.deny, .policy)); return }
                let shown = Task { [presenter] in
                    let answer = await presenter.present(request)
                    self.answer(id, answer, by: .notch)
                }
                let expiry = Task { [wait] in
                    try? await Task.sleep(for: wait)
                    self.answer(id, .deny, by: .timeout)
                }
                waiting[id] = Waiting(request: request, expiresAt: expiresAt, continuation: continuation, helpers: [shown, expiry])
                observers.forEach { $0(.requested(PendingApproval(id: id, request: request, expiresAt: expiresAt))) }
            }
        } onCancel: {
            Task { @MainActor in self.answer(id, .deny, by: .policy) }
        }
        await announced?.value
        clock?.resume()
        let (decision, surface) = answered
        await emit(request, .approvalResolved(id: id, decision: decision, by: surface), status: waiting.values.contains { $0.request.taskID == request.taskID } ? nil : .running)
        try Task.checkCancellation()
        if request.tool == Self.passTool { sessionPass = decision == .deny ? (surface == .timeout || surface == .policy ? .notAsked : .declined) : .granted }
        guard decision != .deny else {
            await log(request, surface == .timeout ? .timedOut : .denied, by: surface)
            if parked != nil { refuse(request, of: parent) }
            throw ChatError.declined(surface == .timeout ? "No one answered in time, so it was declined. Nothing was changed. Do not retry unless asked."
                                                         : "Declined by the user. Nothing was changed. Do not retry unless asked.")
        }
        let ref = try await record(request, .allowed, by: surface)
        if request.tool != Self.passTool { approvedCards += 1 }
        try await markOutward(request)
        await remember(decision, for: request)
        if decision == .alwaysAllow {
            do { try settings.update { if !$0.alwaysAllow.contains(request.key) { $0.alwaysAllow.append(request.key) } } }
            catch { RickLog.error("Could not save always-allow for \(request.tool, privacy: .public).\(request.action, privacy: .public): \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        }
        return Authorization(request: request, ref: ref)
    }

    /// Remembers what an unattended run was refused, so the run's report says so and the person can allow it for the routine.
    private func refuse(_ request: ApprovalRequest, of parent: TaskID?) {
        guard let parent else { return }
        let headline = String(Redaction.redact(request.headline).prefix(BlockedRun.headlineLimit))
        refused[parent, default: []].append(headline)
        if let routine = request.routineID, let grant = ApprovalGrant(for: request, lifetime: .thisRoutine(routine), source: "blocked") { refusedGrants[parent, default: []].append(BlockedGrant(summary: headline, grant: grant)) }
    }

    /// Gives the person the cancel window to call off an outward action that no card asked about. Only the chat is watched: tasks, routines, the CLI and external agents have no one to cancel,
    /// and a reversible write or a read is not worth the wait. A cancel is a soft failure, so the model does not retry.
    private func holdForCancel(_ request: ApprovalRequest, nobodyHere: Bool) async throws {
        guard let cancelWindow, settings.value.cancelWindow, !nobodyHere, request.caller == "chat", request.tool != Self.passTool, request.risk == .externalEffect || request.risk == .destructive else { return }
        guard try await cancelWindow.confirm(request.headline) else {
            await log(request, .denied, by: .notch)
            throw ChatError.declined("Cancelled by the user before it ran. Nothing was changed. Do not retry it unless the user asks.")
        }
    }

    /// Puts an action another gate already approved on the audit log, without asking. Fails closed like `authorize`: when the row cannot be written, the action must not run.
    public func note(_ request: ApprovalRequest) async throws -> Authorization { Authorization(request: request, ref: try await record(request, .allowed, by: noted(request))) }

    private func noted(_ request: ApprovalRequest) -> Surface { sessionPass == .granted ? .sessionPass : tagged("policy", request) }

    /// Closes the audit trail of an allowed action. `result` says what happened in place of `ok` or the error, for an action whose outcome is a verdict. A failure here is logged: the action already happened, and the `decided` row stands.
    public func finish(_ authorization: Authorization, error: String?, undo: String?, result: String? = nil) async {
        guard let audit, authorization.ref != nil else { return }
        var row = Self.row(authorization.request, .allowed, by: noted(authorization.request))
        row.phase = .finished; row.ref = authorization.ref; row.undo = undo
        row.result = result.map { String($0.prefix(200)) } ?? error.map { "error: " + String($0.prefix(200)) } ?? "ok"
        do { try await audit.append(row) } catch { RickLog.fault("Audit could not record the result of \(authorization.request.tool, privacy: .public).\(authorization.request.action, privacy: .public): \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
    }

    /// Adapts a tool that still asks with a plain summary and a yes/no answer.
    public func approval(tool: String, action: String, risk: Risk, askEveryTime: Bool = false, taskID: TaskID? = nil, caller: String = "chat") -> ApprovalPrompt {
        { [self] summary in
            if let destination = Sentinel.destination, (try? await guardOutbound(destination, via: tool, taskID: taskID, caller: caller)) == nil { return false }
            let request = ApprovalRequest(tool: tool, action: action, summary: summary, risk: risk, scope: ApprovalScope.current, askEveryTime: askEveryTime, alwaysAsk: ApprovalScope.alwaysAsk, taskID: taskID, caller: caller)
            if ApprovalScope.readOnlyServerClaim, Hardline.violation(tool: tool, text: summary) == nil {
                await log(request, .allowed, by: .policy)
                return true
            }
            return (try? await authorize(request)) != nil
        }
    }

    private static func newID() -> String { "a_" + UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(6) }

    private static func row(_ request: ApprovalRequest, _ decision: AuditEntry.Decision, by surface: Surface) -> AuditEntry {
        let shown = Redaction.redact(request.summary)
        return AuditEntry(at: .now, phase: .decided, taskID: request.taskID, caller: request.caller, tool: request.tool, action: request.action, risk: request.risk,
                          summary: shown, argsDigest: Redaction.digest("\(request.tool)\n\(request.action)\n" + shown),
                          decision: decision, decidedBy: surface.rawValue, result: nil, outward: request.risk.isOutward, ref: nil, undo: nil)
    }

    /// Fails closed: an action whose decision cannot be written does not run.
    private func record(_ request: ApprovalRequest, _ decision: AuditEntry.Decision, by surface: Surface) async throws -> Int64? {
        guard let audit else { return nil }
        do { return try await audit.append(Self.row(request, decision, by: surface)) }
        catch {
            RickLog.error("Audit write failed for \(request.tool, privacy: .public).\(request.action, privacy: .public): \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
            throw ChatError.unavailable("Rick could not write its audit log, so it did not act. Check free disk space.")
        }
    }

    /// For decisions that stop the action anyway, so a failed write changes nothing for the action. The missing row is logged.
    func log(_ request: ApprovalRequest, _ decision: AuditEntry.Decision, by surface: Surface) async {
        do { _ = try await record(request, decision, by: surface) }
        catch { RickLog.fault("The \(decision, privacy: .public) of \(request.tool, privacy: .public).\(request.action, privacy: .public) is missing from the audit log. The action was stopped anyway: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
    }

    /// Written before the action runs, so a crash inside it is never rerun. Fails closed like the audit log.
    private func markOutward(_ request: ApprovalRequest) async throws {
        guard request.risk.isOutward, let id = request.taskID, let tasks else { return }
        do {
            _ = try await tasks.update(id) { record in
                if record.status.isWorking, record.outwardAt == nil { record.outwardAt = .now }
                return []
            }
        } catch {
            RickLog.error("Could not mark \(request.tool, privacy: .public).\(request.action, privacy: .public) as outward: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
            throw ChatError.unavailable("Rick could not record this action on its task, so it did not act. Check free disk space.")
        }
    }

    /// `status` moves a task that is working to `needsApproval` while an approval is open, and back to `running` when none is left.
    private func emit(_ request: ApprovalRequest, _ event: RickEvent, status: TaskStatus? = nil) async {
        guard let id = request.taskID, let tasks else {
            RickLog.info("An approval event for \(request.tool, privacy: .public).\(request.action, privacy: .public) has no task to go to (\(request.taskID == nil ? "no task id" : "no task store", privacy: .public)). The card is still listed by `rick approvals`.")
            return
        }
        do {
            _ = try await tasks.update(id) { record in
                guard let status, record.status.isWorking, record.status != status else { return [event] }
                record.status = status; record.updatedAt = .now
                return [event, .taskStatus(status: status, reason: "approval")]
            }
            // A helper's card is also shown on the task the person follows, since the CLI and the eval runner subscribe to that one only.
            if let parent = request.parentTaskID, parent != id { _ = try await tasks.update(parent) { _ in [event] } }
        } catch { RickLog.error("Could not publish an approval event for \(request.tool, privacy: .public).\(request.action, privacy: .public): \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]. The card is still listed by `rick approvals`.") }
    }
}

extension Surface {
    /// A spoken answer can be misheard, so it only ever allows once. A phone's answer is held to its scope by `PhoneApprovals`.
    var isSpoken: Bool { self == .voice }
}
