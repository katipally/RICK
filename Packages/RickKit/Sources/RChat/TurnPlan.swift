import Foundation
import FoundationModels
import os

@Generable public enum PlanStatus: String, Sendable { case pending, in_progress, completed, blocked, cancelled }

@Generable public enum PlanCheckKind: String, Sendable { case element, value, file, frontmost }

/// A condition the host reads itself before a step may be completed, so the model's word is never the only evidence.
@Generable public struct PlanCheck: Sendable, Equatable {
    public var kind: PlanCheckKind
    @Guide(description: "App bundle ID or name; element, value, frontmost (app is running; never counts as verified)") public var app: String
    @Guide(description: "element, value: control label. file: path") public var target: String
    @Guide(description: "value: exact text the control holds") public var expected: String
}

@Generable public struct PlanStep: Sendable {
    @Guide(description: "What this step does") public var step: String
    public var status: PlanStatus
    @Guide(description: "Optional proof the host checks before the step may be completed") public var done_when: PlanCheck?
}

@Generable public struct UpdatePlanArguments: Sendable {
    @Guide(description: "Every step in order; replaces the old plan") public var plan: [PlanStep]
}

extension UpdatePlanArguments {
    public static let toolName = "update_plan"
    public static let maxSteps = 12, maxStepCharacters = 160
}

/// A tool that holds the turn's plan, so the turn loop can read it without seeing inside the tool.
public protocol PlanCarrying: Tool {
    var plan: PlanState { get }
}

/// The turn's plan, held by the host: the steps, the proof each one passed, and the calls that did the work.
/// `update_plan` writes it and the turn loop reads it, so open steps, failures and a finished plan are facts of the host, not of the model's say-so.
public final class PlanState: Sendable {
    public enum Proof: Sendable, Equatable {
        case none
        /// The host's own check passed; the text is what it saw.
        case checked(String)
        /// Completed with no check, or one the host could not judge.
        case unverified(String)
    }

    /// One call that did a step's work, as the model made it. `app` is the bundle ID or name the call named.
    public struct Action: Sendable, Equatable {
        public let tool: String
        public let arguments: String
        public let app: String?
        public init(tool: String, arguments: String, app: String?) { self.tool = tool; self.arguments = arguments; self.app = app }
    }

    /// A `file` check's path as the step first saw it, so a file that was already there and untouched is not proof.
    public enum FileStamp: Sendable, Equatable { case absent, present(Date) }

    public struct Item: Sendable, Equatable {
        public var step: String
        public var status: PlanStatus
        public var check: PlanCheck?
        public var proof = Proof.none
        public var actions: [Action] = []
        /// The routes that failed for this step, each as `tool.action`; a repeat of one route is not a new route.
        public var failedRoutes: Set<String> = []
        /// Whether the step was already sent back once for completing without a `done_when` after it changed an app.
        public var askedForCheck = false
        public var fileStamp: FileStamp?
        public var failures: Int { failedRoutes.count }
        public init(step: String, status: PlanStatus, check: PlanCheck? = nil, proof: Proof = .none, actions: [Action] = [], failedRoutes: Set<String> = [], askedForCheck: Bool = false, fileStamp: FileStamp? = nil) {
            self.step = step; self.status = status; self.check = check; self.proof = proof; self.actions = actions; self.failedRoutes = failedRoutes; self.askedForCheck = askedForCheck; self.fileStamp = fileStamp
        }
        /// Whether a call of this step drove an app, so the step's result is on a screen the host can read.
        public var changedApp: Bool { actions.contains { PlanState.appTools.contains($0.tool) } }
    }

    /// A finished plan: every step completed, with its proof and the calls that did it, in order. What a skill store saves.
    public struct Completion: Sendable, Equatable {
        public let steps: [Item]
        /// Every app the calls named, once each, in first-use order.
        public var apps: [String] { steps.flatMap(\.actions).compactMap(\.app).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } } }
        /// Whether every step passed a check of the host's own, with none taken on trust.
        public var verified: Bool { steps.allSatisfy { if case .checked = $0.proof { true } else { false } } }
    }

    /// Routes to try for one step before it counts as exhausted: an API or app CLI, an accessibility action, the pointer.
    public static let routesPerStep = 3
    /// The tools whose acting calls change what an app shows.
    static let appTools: Set<String> = ["computer", "app", "automation"]
    public static let routeOrder = "an API or app CLI first, then an accessibility action, then the pointer"

    /// Transient failures so far, by step text and route; the second one of a route counts, so a route that keeps timing out still runs out.
    private struct State { var items: [Item] = [], reminded = false, transients: [String: Int] = [:] }
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var items: [Item] { state.withLock { $0.items } }

    /// The plan once every step is completed; nil while any is open or there is no plan. O(steps).
    public var completion: Completion? {
        state.withLock { $0.items.isEmpty || $0.items.contains { $0.status != .completed } ? nil : Completion(steps: $0.items) }
    }

    /// A changed list of steps or marks is a new plan, so it may be reminded of once more.
    public func replace(_ items: [Item]) {
        state.withLock { state in
            if state.items.map({ [$0.step, $0.status.rawValue] }) != items.map({ [$0.step, $0.status.rawValue] }) { state.reminded = false }
            state.items = items
        }
    }

    private static func current(_ items: [Item]) -> Int? {
        items.firstIndex { $0.status == .in_progress } ?? items.firstIndex { $0.status == .pending }
    }

    private static func isOpen(_ item: Item) -> Bool { item.status == .pending || item.status == .in_progress }

    /// A failure that says nothing about the route: the target was not there yet, or the app was slow.
    static func isTransient(_ evidence: String) -> Bool {
        let text = evidence.lowercased()
        return ["timed out", "timeout", "not found", "no such", "not yet", "try again"].contains { text.contains($0) }
    }

    /// Files a successful call under the step in progress, else the next one waiting. A call with no plan, or after the last step, is dropped.
    public func record(_ action: Action) {
        state.withLock { if let at = Self.current($0.items) { $0.items[at].actions.append(action) } }
    }

    /// Counts a failed call's `route` (tool and action) against the current step and says what to do next; nil when no step is open, for a failure from a read, and for the first transient failure of a route.
    /// A step is exhausted after `routesPerStep` distinct routes, so a repeat of one route never exhausts it. The result of the call itself is the evidence. O(1).
    public func failure(route: String, reads: Bool, evidence: String) -> String? {
        state.withLock { state in
            guard !reads, let at = Self.current(state.items) else { return nil }
            if Self.isTransient(evidence) {
                let key = state.items[at].step + "|" + route
                state.transients[key, default: 0] += 1
                guard state.transients[key, default: 0] >= 2 else { return nil }
            }
            state.items[at].failedRoutes.insert(route)
            let (number, name, tries) = (at + 1, state.items[at].step, state.items[at].failures)
            if tries >= Self.routesPerStep {
                return "Step \(number) (\(name)) failed on \(tries) routes. Routes are exhausted: tell the user what failed and what you need, or skip the step if the goal still holds without it."
            }
            return "Step \(number) (\(name)) failed. Read the evidence above, then revise the step with update_plan or try the next route: \(Self.routeOrder). Do not stop to report yet."
        }
    }

    /// What a repeat warning adds while a plan is open, so a stuck route becomes a replan and not a halt.
    public var replanHint: String {
        state.withLock { state in
            guard let at = Self.current(state.items) else { return "" }
            return " Your plan is open at step \(at + 1) (\(state.items[at].step)): treat this route as failed, revise that step with update_plan and use the next route (\(Self.routeOrder))."
        }
    }

    /// The one reminder for a reply that ends with steps still open; nil after it was given, and when none is open.
    public func reminder() -> String? {
        state.withLock { state in
            guard !state.reminded, let at = Self.current(state.items) else { return nil }
            state.reminded = true
            let open = state.items.filter(Self.isOpen).count
            return "Your plan still has \(open) open step\(open == 1 ? "" : "s"), next: step \(at + 1) (\(state.items[at].step)). Continue it, or revise the plan if it no longer fits. If a step failed, try the next route (\(Self.routeOrder)). Finish with a final answer only when every step is done, or you are blocked by a permission, a login, a CAPTCHA or an action the user must confirm: then say which step and why."
        }
    }
}
