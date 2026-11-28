import Foundation
import RChat
import RCore

public enum WorkLimits {
    public static let stepCoalesce = Duration.milliseconds(1500)
    public static let stepsPerBatch = 25
    public static let maxStepsPerTask = 200
    public static let titleMax = 200, detailMax = 1_024, progressMax = 500, summaryMax = 6_144, reportMax = 8_192
    public static let queueExpiry: TimeInterval = 6 * 3600
    public static let leaseTTL: TimeInterval = 90, leaseRenew: TimeInterval = 30
    public static let holdToAllowMs = 1200
    public static let heartbeatHolding: TimeInterval = 300
    public static let staleWhileHolding: TimeInterval = 12 * 60, staleOtherwise: TimeInterval = 3 * 3600
    public static let projectionPresenceWindow: TimeInterval = 14 * 86_400
    /// Phone foreground polling while a Mac task or approval is active: first element is the start, multiply index by backoff after 3 empty fetches. Low Power Mode doubles each.
    public static let phonePoll: [Duration] = [.seconds(5), .seconds(8), .seconds(12), .seconds(20)]
    /// Mac fetch cadence while a phone-origin task or pending approval exists.
    public static let macActivePoll: [Duration] = [.seconds(10), .seconds(20), .seconds(30)]
    public static let macSafetyInterval: TimeInterval = 300, macSafetyTolerance: TimeInterval = 150
}

public enum MacTaskState: String, Codable, Sendable, CaseIterable {
    case requested, claimed, running, waiting, needsApproval, needsInput, done, failed, cancelled
    public var isTerminal: Bool { self == .done || self == .failed || self == .cancelled }

    /// The relay's only mapping from the engine. A failed task's `outcome` travels in its own field, so it does not change the state.
    public init(engine: TaskStatus, outcome: TaskOutcome?) {
        switch engine {
        case .queued: self = .claimed
        case .running: self = .running
        case .waiting, .paused: self = .waiting
        case .needsApproval: self = .needsApproval
        case .needsInput: self = .needsInput
        case .completed: self = .done
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        }
    }
}

public struct MacTaskView: Identifiable, Sendable, Equatable {
    public let id: TaskID
    public var origin: String                 // phone, mac, routine, crew
    public var conversation: String?
    public var title: String, goal: String, doneWhen: String?
    public var state: MacTaskState
    public var progress: String, report: String?
    public var outcome: String?
    public var stepCount: Int
    public var cancelRequested: Bool
    public var deviceName: String?
    public var createdAt: Date, updatedAt: Date
    /// True when `state == .requested` and the claiming Mac looks asleep: the UI says "Queued".
    public var queued: Bool

    public init(id: TaskID, origin: String, conversation: String? = nil, title: String, goal: String, doneWhen: String? = nil, state: MacTaskState, progress: String = "", report: String? = nil,
                outcome: String? = nil, stepCount: Int = 0, cancelRequested: Bool = false, deviceName: String? = nil, createdAt: Date, updatedAt: Date, queued: Bool = false) {
        self.id = id; self.origin = origin; self.conversation = conversation; self.title = title; self.goal = goal; self.doneWhen = doneWhen; self.state = state; self.progress = progress; self.report = report
        self.outcome = outcome; self.stepCount = stepCount; self.cancelRequested = cancelRequested; self.deviceName = deviceName; self.createdAt = createdAt; self.updatedAt = updatedAt; self.queued = queued
    }
}

public struct MacStepView: Identifiable, Sendable, Equatable {
    public enum Kind: String, Sendable { case tool, notice, approval, plan }
    public enum Status: String, Sendable { case running, ok, failed, refused }
    public var id: String { "\(taskID)-\(n)" }
    public let taskID: TaskID, n: Int
    public var kind: Kind, title: String, detail: String?, status: Status, ms: Int?

    public init(taskID: TaskID, n: Int, kind: Kind, title: String, detail: String? = nil, status: Status, ms: Int? = nil) {
        self.taskID = taskID; self.n = n; self.kind = kind; self.title = title; self.detail = detail; self.status = status; self.ms = ms
    }
}

public enum ApprovalState: String, Sendable { case pending, allowed, denied, expired, answeredOnMac }

public struct ApprovalView: Identifiable, Sendable, Equatable {
    public let id: String
    public var taskID: TaskID?, taskTitle: String?
    public var tool: String, action: String, summary: String
    public var truncated: Bool
    public var risk: Risk, shownRisk: Risk?
    public var deviceName: String
    public var expiresAt: Date, createdAt: Date
    public var state: ApprovalState
    public var decidedBy: String?, decidedAt: Date?
    /// The answers beyond allow once that the asking Mac or phone accepts for this request, in the order a card lists them. Empty from a Mac that does not say.
    public var scopes: [ApprovalDecision]
    /// The Mac's own flag for a request a person must read first; `RemoteApprovalPolicy` keeps such a request out of a banner or the Island.
    public var askEveryTime: Bool
    public var requiresHold: Bool { (shownRisk ?? risk).isHighStakes }

    public init(id: String, taskID: TaskID? = nil, taskTitle: String? = nil, tool: String, action: String, summary: String, truncated: Bool = false, risk: Risk, shownRisk: Risk? = nil,
                deviceName: String, expiresAt: Date, createdAt: Date, state: ApprovalState, decidedBy: String? = nil, decidedAt: Date? = nil, scopes: [ApprovalDecision] = [], askEveryTime: Bool = false) {
        self.id = id; self.taskID = taskID; self.taskTitle = taskTitle; self.tool = tool; self.action = action; self.summary = summary; self.truncated = truncated; self.risk = risk; self.shownRisk = shownRisk
        self.deviceName = deviceName; self.expiresAt = expiresAt; self.createdAt = createdAt; self.state = state; self.decidedBy = decidedBy; self.decidedAt = decidedAt; self.scopes = scopes; self.askEveryTime = askEveryTime
    }
}

/// The wire form of `ApprovalView.scopes`: raw values joined by commas. A value this build does not know is skipped, so a newer Mac cannot make an older phone offer something it cannot send.
enum ApprovalScopes {
    static func encode(_ scopes: [ApprovalDecision]) -> String { scopes.map(\.rawValue).joined(separator: ",") }

    static func decode(_ text: String?) -> [ApprovalDecision] {
        (text ?? "").split(separator: ",").compactMap { ApprovalDecision(rawValue: String($0)) }.filter { $0 != .allowOnce && $0 != .deny }
    }
}

/// Why a Mac's awake hold is not running although the person wants it. The raw values are what the presence record carries.
public enum HoldRelease: String, Sendable, Equatable {
    case batteryLow = "battery_low", thermal, lowPower = "low_power", timeCap = "time_cap", helperUnavailable = "helper_unavailable"
}

public struct MacPresenceView: Identifiable, Sendable, Equatable {
    public enum State: Sendable, Equatable { case online, onBattery, lowPower, asleep(lastSeen: Date), notRunning, unknown }
    public let id: String
    public var name: String, model: String?
    public var state: State
    public var plugged: Bool?, holding: Bool, lidHelperReady: Bool, stayReachable: Bool
    /// `lidAwake` is true only while the Mac's helper holds the lid lease; `lidWanted` is the setting.
    public var lidAwake: Bool, lidWanted: Bool
    public var holdRelease: HoldRelease?
    public var curtain: CurtainState
    public var activeTaskTitle: String?
    public var lastSeen: Date

    public init(id: String, name: String, model: String? = nil, state: State, plugged: Bool? = nil, holding: Bool = false, lidHelperReady: Bool = false, stayReachable: Bool = false, lidAwake: Bool = false,
                lidWanted: Bool = false, holdRelease: HoldRelease? = nil, curtain: CurtainState = .off, activeTaskTitle: String? = nil, lastSeen: Date) {
        self.id = id; self.name = name; self.model = model; self.state = state; self.plugged = plugged; self.holding = holding; self.lidHelperReady = lidHelperReady; self.stayReachable = stayReachable
        self.lidAwake = lidAwake; self.lidWanted = lidWanted; self.holdRelease = holdRelease; self.curtain = curtain; self.activeTaskTitle = activeTaskTitle; self.lastSeen = lastSeen
    }
}

public struct MacWorkSnapshot: Sendable, Equatable {
    public var tasks: [MacTaskView], approvals: [ApprovalView], macs: [MacPresenceView]
    public init(tasks: [MacTaskView] = [], approvals: [ApprovalView] = [], macs: [MacPresenceView] = []) { self.tasks = tasks; self.approvals = approvals; self.macs = macs }
}

/// Phone side facade over the synced rows. Reads come from GRDB observation, writes are records.
public protocol MacWorking: Sendable {
    func request(goal: String, doneWhen: String?, conversation: String) async throws -> TaskID
    func cancel(_ task: TaskID) async throws
    func decide(_ approval: String, _ decision: ApprovalDecision, holdMs: Int) async throws
    func setPreference(mac: String, stayReachable: Bool?, lidAwake: Bool?) async throws
    func steps(of task: TaskID, limit: Int) async -> [MacStepView]
    /// Newest-wins (`bufferingNewest(1)`); yields on every local change of the work tables.
    func snapshots() -> AsyncStream<MacWorkSnapshot>
    /// The UI says whether it shows anything live. Interest on starts the foreground poll in `WorkLimits.phonePoll`; off stops it. Zero polling otherwise.
    func setLiveInterest(_ on: Bool) async
}

public protocol PhoneTaskLookup: Sendable { func owns(_ task: TaskID) async -> Bool }

public struct MacDeviceInfo: Sendable {
    public var id: String, name: String, model: String, appVersion: String
    public init(id: String, name: String, model: String, appVersion: String) { self.id = id; self.name = name; self.model = model; self.appVersion = appVersion }
}

/// What the Mac's curtain shows the phone: off, black and unlocked for Rick, locked after a touch, waiting for the lid to open because no virtual display could be made, or unavailable without Input Monitoring or the lock call.
/// An older phone reading a newer value falls back to `off` (`MacWorkClient`).
public enum CurtainState: String, Sendable { case off, engaged, locked, needsLidOpen, unavailable }

public struct PresenceInputs: Sendable {
    public var plugged: Bool?, holding: Bool, lowPower: Bool, lidHelperReady: Bool, stayReachable: Bool, lidAwake: Bool, lidWanted: Bool, holdRelease: HoldRelease?, activeTask: String?, curtain: CurtainState
    public init(plugged: Bool? = nil, holding: Bool = false, lowPower: Bool = false, lidHelperReady: Bool = false, stayReachable: Bool = false, lidAwake: Bool = false, lidWanted: Bool = false,
                holdRelease: HoldRelease? = nil, activeTask: String? = nil, curtain: CurtainState = .off) {
        self.plugged = plugged; self.holding = holding; self.lowPower = lowPower; self.lidHelperReady = lidHelperReady; self.stayReachable = stayReachable; self.lidAwake = lidAwake
        self.lidWanted = lidWanted; self.holdRelease = holdRelease; self.activeTask = activeTask; self.curtain = curtain
    }
}

public protocol SettingsApplying: Sendable { func applyMacPreference(stayReachable: Bool?, lidAwake: Bool?) async }
