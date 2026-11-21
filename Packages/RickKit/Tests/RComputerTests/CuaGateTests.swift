import Foundation
import RHome
import Testing
@testable import RChat
@testable import RComputer
import RTestSupport

@MainActor private final class Cards: ApprovalPresenter {
    private(set) var asked: [ApprovalRequest] = []
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { asked.append(request); return .allowOnce }
}

@MainActor private final class AuditLog {
    private(set) var rows: [(action: String, summary: String, risk: Risk)] = []
    private(set) var closed: [String] = []
    var verbs: [String] { rows.map(\.action) }
    var audit: CuaTurnGate.Audit {
        { [self] action, summary, risk in
            rows.append((action, summary, risk))
            return { [self] result in closed.append(result) }
        }
    }
}

private let apps: [pid_t: (bundleID: String, name: String)] = [
    1: ("com.t.alpha", "Alpha"), 2: ("com.1password.1password", "1Password"), 3: ("com.apple.Terminal", "Terminal"),
]

private func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

@MainActor private struct Rig {
    let cards = Cards()
    let log = AuditLog()
    let gate: CuaTurnGate
    let budget: ComputerBudget

    init(mode: ApprovalMode = .auto, controlOn: Bool = true, readOnly: Bool = false, calls: Int = ComputerBudget.callLimit) throws {
        let file = ConfigFile(url: TestScratch.url("rick-gate-\(UUID().uuidString).json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        try file.update { $0.approvalMode = mode; $0.appControl = controlOn }
        let approver = Approver(settings: file, presenter: cards, sessionPass: .declined)
        let consent = AppConsent(approveAction: approver.approval(tool: "computer", action: "act", risk: .destructive, askEveryTime: true),
                                 approveSensitive: approver.approval(tool: "computer", action: "sensitive", risk: .system, askEveryTime: true), controlOn: { controlOn })
        budget = ComputerBudget(calls: calls)
        gate = CuaTurnGate(consent: consent, budget: budget, audit: log.audit, status: ComputerUseStatus(), awake: DisplayAwake(), readOnly: readOnly, taskID: nil, controlOn: { controlOn },
                           running: { apps[$0] }, panes: { _ in [] })
    }

    func call(_ tool: String, _ arguments: String) async throws { try await gate.before(tool, try json(arguments)) }
}

@MainActor
struct CuaGateTests {
    // MARK: Sensitive apps

    @Test func aSensitiveAppAsksEvenOnAutoAndAnOrdinaryOneDoesNot() async throws {
        let rig = try Rig()
        try await rig.call("click", #"{"pid":1,"x":4,"y":5}"#)
        #expect(rig.cards.asked.isEmpty)
        try await rig.call("click", #"{"pid":2,"x":4,"y":5}"#)
        #expect(rig.cards.asked.count == 1 && rig.cards.asked[0].alwaysAsk)
    }

    @Test func typingIntoATerminalAsksWithTheExactTextOutsideAuto() async throws {
        let rig = try Rig(mode: .askOnce)
        try await rig.call("type_text", #"{"pid":3,"text":"rm -rf x"}"#)
        #expect(rig.cards.asked.contains { $0.summary.contains("Exact text:\nrm -rf x") })
        try await Rig().call("type_text", #"{"pid":3,"text":"ls"}"#)
    }

    @Test func aSecureFieldRefusesTypingWithoutAsking() async throws {
        let rig = try Rig()
        let snapshot = try json(#"{"structuredContent":{"snapshot_id":"s1","pid":1,"elements":[{"element_token":"s1:7","role":"AXSecureTextField","label":"Password"}]}}"#)
        await rig.gate.after("get_window_state", try json(#"{"pid":1}"#), snapshot)
        await #expect(throws: CuaRefusal.self) { try await rig.call("type_text", #"{"element_token":"s1:7","text":"hunter2"}"#) }
    }

    // MARK: Control switch

    @Test func withControlOffEveryActingCallIsRefusedAndAReadIsNot() async throws {
        let rig = try Rig(controlOn: false)
        for (tool, arguments) in [("click", #"{"pid":1,"x":1,"y":1}"#), ("type_text", #"{"pid":1,"text":"a"}"#), ("press_key", #"{"pid":1,"key":"return"}"#), ("launch_app", #"{"name":"Notes"}"#), ("click", #"{"x":1,"y":1}"#)] {
            await #expect(throws: ChatError.self, "\(tool) \(arguments)") { try await rig.call(tool, arguments) }
        }
        try await rig.call("get_window_state", #"{"pid":1,"window_id":3}"#)
        try await rig.call("list_apps", "{}")
    }

    @Test func aRefusedCallSpendsNothingAndLeavesNoOpenAuditRow() async throws {
        let rig = try Rig(controlOn: false, calls: 1)
        await #expect(throws: ChatError.self) { try await rig.call("click", #"{"pid":1,"x":1,"y":1}"#) }
        #expect(rig.log.rows.isEmpty)
        try await Rig(calls: 1).call("click", #"{"pid":1,"x":1,"y":1}"#)
    }

    // MARK: Read-only turns

    @Test func aReadOnlyTurnRefusesActingAndAllowsReadingAndNavigating() async throws {
        let rig = try Rig(readOnly: true)
        for (tool, arguments) in [("click", #"{"pid":1,"x":1,"y":1}"#), ("type_text", #"{"pid":1,"text":"a"}"#), ("set_value", #"{"pid":1,"element_token":"s:1","value":"a"}"#),
                                  ("press_key", #"{"pid":1,"key":"a"}"#), ("invoke_menu", #"{"pid":1,"path":["File","Save"]}"#), ("drag", #"{"pid":1,"x":1,"y":1,"to_x":2,"to_y":2}"#),
                                  ("launch_app", #"{"name":"Mail","additional_arguments":["--x"]}"#), ("clipboard_write", #"{"text":"a"}"#),
                                  ("run_steps", #"{"pid":1,"steps":[{"tool":"scroll","args":{"direction":"down"}},{"tool":"type_text","args":{"text":"a"}}]}"#)] {
            await #expect(throws: CuaRefusal.self, "\(tool) \(arguments)") { try await rig.call(tool, arguments) }
        }
        try await rig.call("get_window_state", #"{"pid":1,"window_id":3}"#)
        try await rig.call("list_windows", "{}")
        try await rig.call("zoom", #"{"pid":1}"#)
        try await rig.call("scroll", #"{"pid":1,"direction":"down"}"#)
        try await rig.call("bring_to_front", #"{"pid":1,"window_id":3}"#)
        try await rig.call("launch_app", #"{"bundle_id":"com.apple.Safari","urls":["https://example.com"]}"#)
        try await rig.call("launch_app", #"{"name":"Notes"}"#)
    }

    @Test func theReadOnlyRefusalDispatchesNothingAndSpendsNothing() async throws {
        let rig = try Rig(readOnly: true, calls: 1)
        await #expect(throws: CuaRefusal.self) { try await rig.call("click", #"{"pid":1,"x":1,"y":1}"#) }
        #expect(rig.log.rows.isEmpty)
        try await rig.call("scroll", #"{"pid":1,"direction":"down"}"#)
        #expect(rig.log.verbs == ["scroll"])
    }

    // MARK: run_steps

    @Test func runStepsGatesEveryStepsAppNotOnlyTheFirst() async throws {
        let rig = try Rig()
        try await rig.call("run_steps", #"{"steps":[{"tool":"click","args":{"pid":1,"x":1,"y":1}},{"tool":"click","args":{"pid":2,"x":1,"y":1}}]}"#)
        #expect(rig.cards.asked.count == 1 && rig.cards.asked[0].alwaysAsk)
        #expect(rig.cards.asked[0].summary.contains("1Password"))
    }

    @Test func aStepTakesTheBatchsPidAndAnOwnPidOverridesIt() async throws {
        let rig = try Rig()
        try await rig.call("run_steps", #"{"pid":1,"steps":[{"click":{"x":1,"y":1}},{"tool":"click","x":2,"y":2}]}"#)
        #expect(rig.cards.asked.isEmpty)
        try await rig.call("run_steps", #"{"pid":1,"steps":[{"tool":"click","args":{"x":1,"y":1}},{"tool":"click","args":{"pid":2,"x":1,"y":1}}]}"#)
        #expect(rig.cards.asked.count == 1)
    }

    @Test func theBudgetIsChargedPerStepAndNotForReads() async throws {
        let rig = try Rig(calls: 3)
        try await rig.call("get_window_state", #"{"pid":1,"window_id":3}"#)
        try await rig.call("run_steps", #"{"pid":1,"steps":[{"tool":"click","args":{"x":1,"y":1}},{"tool":"press_key","args":{"key":"a"}},{"tool":"scroll","args":{"direction":"down"}}]}"#)
        await #expect(throws: ChatError.self) { try await rig.call("click", #"{"pid":1,"x":1,"y":1}"#) }
    }

    @Test func aBatchLongerThanTheBudgetStopsPartWay() async throws {
        let rig = try Rig(calls: 2)
        await #expect(throws: ChatError.self) {
            try await rig.call("run_steps", #"{"pid":1,"steps":[{"tool":"click","args":{"x":1,"y":1}},{"tool":"click","args":{"x":2,"y":2}},{"tool":"click","args":{"x":3,"y":3}}]}"#)
        }
        #expect(rig.log.verbs == ["click", "click"])
        #expect(rig.log.closed.count == 2 && rig.log.closed.allSatisfy { $0 == "refused before it ran" })
    }

    // MARK: Audit

    @Test func everyToolIsAuditedUnderItsVerb() async throws {
        let cases: [(tool: String, arguments: String, verb: String, risk: Risk)] = [
            ("get_window_state", #"{"pid":1,"window_id":3}"#, "observe", .read), ("list_apps", "{}", "observe", .read), ("list_windows", "{}", "observe", .read),
            ("zoom", #"{"pid":1}"#, "observe", .read), ("get_screen_size", "{}", "observe", .read), ("verify_state", #"{"pid":1}"#, "observe", .read),
            ("click", #"{"pid":1,"x":1,"y":1}"#, "click", .system), ("double_click", #"{"pid":1,"x":1,"y":1}"#, "click", .system), ("right_click", #"{"pid":1,"x":1,"y":1}"#, "click", .system),
            ("type_text", #"{"pid":1,"text":"a"}"#, "type", .system), ("set_value", #"{"pid":1,"element_token":"s:1","value":"a"}"#, "type", .system),
            ("press_key", #"{"pid":1,"key":"a"}"#, "key", .system), ("hotkey", #"{"pid":1,"keys":["cmd","a"]}"#, "hotkey", .system),
            ("invoke_menu", #"{"pid":1,"path":["File","New"]}"#, "menu", .system), ("launch_app", #"{"name":"Notes"}"#, "launch", .system),
            ("set_window_frame", #"{"pid":1,"window_id":3,"x":0,"y":0,"width":9,"height":9}"#, "window", .system), ("bring_to_front", #"{"pid":1,"window_id":3}"#, "window", .system),
            ("scroll", #"{"pid":1,"direction":"down"}"#, "scroll", .system), ("drag", #"{"pid":1,"x":1,"y":1,"to_x":2,"to_y":2}"#, "drag", .system),
            ("clipboard_write", #"{"pid":1,"text":"a"}"#, "act", .system),
        ]
        for item in cases {
            let rig = try Rig()
            try await rig.call(item.tool, item.arguments)
            #expect(rig.log.verbs == [item.verb] && rig.log.rows.first?.risk == item.risk, "\(item.tool)")
        }
    }

    @Test func runStepsAuditsEachStepUnderItsOwnVerbAndTheBatchNotAtAll() async throws {
        let rig = try Rig()
        try await rig.call("run_steps", #"{"pid":1,"steps":[{"tool":"click","args":{"x":1,"y":1}},{"tool":"type_text","args":{"text":"hi"}},{"tool":"press_key","args":{"key":"return"}},{"tool":"hotkey","args":{"keys":["cmd","s"]}}]}"#)
        #expect(rig.log.verbs == ["click", "type", "key", "hotkey"])
    }

    @Test func theDriversOwnHousekeepingReadsAreNotAudited() async throws {
        let rig = try Rig()
        for tool in ["check_permissions", "health_report", "get_config", "get_guide", "get_recording_state", "get_cursor_position"] { try await rig.call(tool, "{}") }
        #expect(rig.log.rows.isEmpty)
    }

    @Test func theAuditSummaryCountsTypedTextAndNeverQuotesIt() async throws {
        let rig = try Rig()
        try await rig.call("type_text", #"{"pid":1,"text":"hunter2 secret"}"#)
        try await rig.call("press_key", #"{"pid":1,"key":"s"}"#)
        let summaries = rig.log.rows.map(\.summary)
        #expect(summaries[0].contains("text=14 chars") && !summaries[0].contains("hunter2"))
        #expect(!summaries[1].contains("keys="))
    }

    @Test func afterARunTheRowClosesWithTheVerdict() async throws {
        let rig = try Rig()
        let arguments = try json(#"{"pid":1,"x":1,"y":1}"#)
        try await rig.gate.before("click", arguments)
        await rig.gate.after("click", arguments, try json(#"{"structuredContent":{"effect":"confirmed"}}"#))
        #expect(rig.log.closed.count == 1 && rig.log.closed[0].hasPrefix("effect=confirmed ms="))
        try await rig.gate.before("click", arguments)
        await rig.gate.after("click", arguments, nil)
        #expect(rig.log.closed.last?.hasPrefix("effect=cancelled ms=") == true)
    }
}
