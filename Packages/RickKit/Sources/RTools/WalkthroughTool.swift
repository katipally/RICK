import AppKit
import ApplicationServices
import Foundation
import FoundationModels
import RChat
import RComputer
import RToolsCore

@Generable public struct WalkthroughStepArguments: Sendable {
    @Guide(description: "One short sentence telling the user what to do, spoken aloud, such as: Click the Share button.") public var instruction: String
    @Guide(description: "The app that shows the control, by its name in the menu bar.") public var app: String
    @Guide(description: "The control's accessibility role, such as button, text field, menu item, checkbox. Empty for any.") public var role: String
    @Guide(description: "The control's name exactly as get_window_state lists it, not the symbol drawn on it: a + key is named Add and = is named Equals. Rick points at it.") public var title: String
    @Guide(description: "How Rick knows the user did it: appears (this control or expectTitle shows), gone (it is no longer shown), focused (it has keyboard focus), valueContains (its value contains expectText).") public var expect: String
    @Guide(description: "The control to check instead of the anchor, when the step changes something else, such as the dialog that opens. Omit to check the anchor.") public var expectTitle: String?
    @Guide(description: "valueContains: the text the value must contain.") public var expectText: String?
}

@Generable public struct WalkthroughArguments: Sendable {
    @Guide(description: "start begins a walkthrough from steps. next moves on when the user says next. stop ends it when they say stop.") public var action: String
    @Guide(description: "start: 1 to 15 steps, in order, each about a control that exists in the app now.") public var steps: [WalkthroughStepArguments]?
}

/// Teaches by showing: it points at the real control, says each step, and moves on only when the user did it. It has no way to click, type or press a key.
public struct WalkthroughTool: Tool {
    public let name = "walkthrough"
    public let description = "Teach the user how to do something in an app, step by step, when they ask how or want to be shown. Rick points at each control on screen and says the step; the user does it themselves and Rick moves on when it is done. Rick never clicks or types here. Plan 1 to 15 steps from what is on screen (get_window_state first), one step for every control the user must use in order, none skipped and a control used twice listed twice, then start. When the user says next or stop, call next or stop. Use the driver tools (run_steps, invoke_menu) instead when the user wants it done for them."
    static let limit = 15
    let gate: ToolGate
    let say: (@MainActor @Sendable (String) async -> Void)?
    let stopSpeech: (@MainActor @Sendable () -> Void)?

    public func call(arguments a: WalkthroughArguments) async throws -> String {
        let action = a.action.trimmingCharacters(in: .whitespaces).lowercased()
        return try await gate.run(name, action, "\(a.steps?.count ?? 0) steps", ask: { nil }) {
            switch action {
            case "start": return try await start(a.steps ?? [])
            case "next":
                await MainActor.run { WalkthroughRunner.active?.send(.next) }
                return await progress()
            case "stop":
                let running = await MainActor.run { () -> Bool in
                    let running = WalkthroughRunner.active != nil
                    WalkthroughRunner.stopActive()
                    if !running { ShowTell.eraseInk() }
                    return running
                }
                return running ? "Walkthrough stopped; the drawings are gone. Tell the user in one short sentence that it is stopped."
                    : "No walkthrough was running, so nothing was stopped. Show & Tell marks on screen are cleared. Tell the user in one short sentence that the marks are gone."
            default: throw ChatError.invalidRequest("walkthrough only shows and tells: it never clicks, types or presses keys for the user. Use action start, next or stop.")
            }
        }
    }

    private func start(_ arguments: [WalkthroughStepArguments]) async throws -> String {
        guard (1...Self.limit).contains(arguments.count) else { throw ChatError.invalidRequest("Give 1 to \(Self.limit) steps.") }
        guard AXIsProcessTrusted() else { throw SoftFailure("Accessibility access is off, so Rick cannot find controls on screen. The user can turn it on in System Settings, Privacy and Security, Accessibility.") }
        let steps = try arguments.map(Self.step)
        var asked = Set<String>()
        for step in steps where asked.insert(step.anchor.app.lowercased()).inserted {
            let bundleID = NSWorkspace.shared.runningApplications.first { $0.localizedName?.lowercased() == step.anchor.app.lowercased() }?.bundleIdentifier ?? ""
            try await AppControlGate.authorize(bundleID: bundleID, appName: step.anchor.app, risk: .read, summary: "Point at controls in \(step.anchor.app) and say what to do. Rick will not click or type.", approver: gate.approver)
        }
        if let miss = await WalkthroughRunner.preflight(steps) { throw SoftFailure(miss) }
        let (say, stopSpeech) = (self.say, self.stopSpeech)
        await MainActor.run {
            let runner = WalkthroughRunner(steps: steps, stage: ScreenWalkthrough(say: say, stopSpeech: stopSpeech))
            Task { _ = await runner.run() }
        }
        return "Walkthrough started with \(steps.count) steps. Step 1 is being shown and spoken; do not repeat it. Do not write point or ink tags: the walkthrough draws its own mark. Say nothing more until the user speaks. Call next when they say next, stop when they say stop. A step finishes by itself when the user does it."
    }

    private func progress() async -> String {
        await MainActor.run {
            guard let runner = WalkthroughRunner.active else { return WalkthroughRunner.lastMiss.map { WalkthroughRunner.anchorNotFound($0.step) } ?? "No walkthrough is running." }
            return "Now on step \(runner.index + 1) of \(runner.steps.count)."
        }
    }

    static func step(_ a: WalkthroughStepArguments) throws -> WalkthroughStep {
        guard let condition = WalkthroughExpect.Condition(rawValue: a.expect.trimmingCharacters(in: .whitespaces)) else {
            throw ChatError.invalidRequest("expect must be one of \(WalkthroughExpect.Condition.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        guard let instruction = a.instruction.nonEmpty, let app = a.app.nonEmpty, let title = a.title.nonEmpty else { throw ChatError.invalidRequest("Each step needs instruction, app and title.") }
        return WalkthroughStep(instruction: instruction, anchor: WalkthroughAnchor(app: app, role: a.role, title: title),
                               expect: WalkthroughExpect(condition: condition, title: a.expectTitle?.nonEmpty, text: a.expectText ?? ""))
    }
}

extension RickTools {
    /// `walkthrough`, built for one turn. Pointing only shows something and the tool cannot act, so a read-only turn keeps it and it never asks except for a sensitive app.
    /// `say` and `stopSpeech` are Rick's voice; without them the step is drawn and spoken only by the reply.
    public static func walkthrough(approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, taskID: TaskID? = nil, caller: String = "chat",
                                   say: (@MainActor @Sendable (String) async -> Void)? = nil, stopSpeech: (@MainActor @Sendable () -> Void)? = nil) -> [any Tool] {
        [WalkthroughTool(gate: ToolGate(approver: approver, trace: trace, results: results, taskID: taskID, caller: caller), say: say, stopSpeech: stopSpeech)]
    }
}
