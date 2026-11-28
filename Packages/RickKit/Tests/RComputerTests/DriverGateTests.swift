import Foundation
import RHome
import Testing
@testable import RChat
@testable import RComputer
import RTestSupport

@MainActor private final class Cards: ApprovalPresenter {
    private(set) var asked: [ApprovalRequest] = []
    /// What the person does while the card is up, before they allow it.
    var meanwhile: @MainActor () -> Void = {}
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { asked.append(request); meanwhile(); return .allowOnce }
}

@MainActor private final class AuditLog {
    private(set) var rows: [(action: String, summary: String, risk: Risk)] = []
    private(set) var closed: [String] = []
    var verbs: [String] { rows.map(\.action) }
    var audit: DriverTurnGate.Audit {
        { [self] action, summary, risk in
            rows.append((action, summary, risk))
            return { [self] result in closed.append(result) }
        }
    }
}

private let apps: [pid_t: (bundleID: String, name: String)] = [
    1: ("com.t.alpha", "Alpha"), 2: ("com.1password.1password", "1Password"), 3: ("com.apple.Terminal", "Terminal"),
    4: ("com.apple.mail", "Mail"), 5: ("com.apple.MobileSMS", "Messages"), 6: ("com.apple.Safari", "Safari"),
    7: ("us.zoom.xos", "Zoom"), 8: ("im.riot.app", "Element"), 9: ("com.readdle.SparkDesktop", "Spark"),
]

private func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

@MainActor private struct Rig {
    let cards = Cards()
    let log = AuditLog()
    let gate: DriverTurnGate
    let budget: ComputerBudget
    let takeover = Takeover(control: TaskControl(), host: DriverHost(), listens: { false })

    init(mode: ApprovalMode = .auto, controlOn: Bool = true, readOnly: Bool = false, calls: Int = ComputerBudget.callLimit) throws {
        let file = ConfigFile(url: TestScratch.url("rick-gate-\(UUID().uuidString).json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        try file.update { $0.approvalMode = mode; $0.appControl = controlOn }
        let approver = Approver(settings: file, presenter: cards, sessionPass: .declined)
        let consent = AppConsent(approveAction: approver.approval(tool: "computer", action: "act", risk: .destructive, askEveryTime: true),
                                 approveSensitive: approver.approval(tool: "computer", action: "sensitive", risk: .system, askEveryTime: true), controlOn: { controlOn })
        budget = ComputerBudget(calls: calls)
        gate = DriverTurnGate(consent: consent, budget: budget, audit: log.audit, status: ComputerUseStatus(), awake: DisplayAwake(), readOnly: readOnly, taskID: nil, controlOn: { controlOn },
                           running: { apps[$0] }, panes: { _ in [] }, takeover: takeover)
    }

    /// A window read of `pid` whose rows are `token` with `role`, as the gate learns it after the call.
    func read(_ pid: Int, _ elements: String) async throws {
        await gate.after("get_window_state", try json(#"{"pid":\#(pid)}"#), try json(#"{"structuredContent":{"snapshot_id":"s\#(pid)","pid":\#(pid),"window_id":3,"elements":[\#(elements)]}}"#))
    }

    @discardableResult func call(_ tool: String, _ arguments: String) async throws -> JSONValue { try await gate.before(tool, try json(arguments)) }
}

@MainActor
struct DriverGateTests {
    // MARK: Sensitive apps

    @Test func aSensitiveAppAsksEvenOnAutoAndAnOrdinaryOneDoesNot() async throws {
        let rig = try Rig()
        try await rig.call("click", #"{"pid":1,"x":4,"y":5}"#)
        #expect(rig.cards.asked.isEmpty)
        try await rig.call("click", #"{"pid":2,"x":4,"y":5}"#)
        #expect(rig.cards.asked.count == 1 && rig.cards.asked[0].alwaysAsk)
    }

    @Test func aSecureFieldRefusesTypingWithoutAsking() async throws {
        let rig = try Rig()
        let snapshot = try json(#"{"structuredContent":{"snapshot_id":"s1","pid":1,"elements":[{"element_token":"s1:7","role":"AXSecureTextField","label":"Password"}]}}"#)
        await rig.gate.after("get_window_state", try json(#"{"pid":1}"#), snapshot)
        await #expect(throws: DriverRefusal.self) { try await rig.call("type_text", #"{"element_token":"s1:7","text":"hunter2"}"#) }
    }

    // MARK: Wording

    @Test func aCallIsWordedByItsAppItsControlAndItsBatch() async throws {
        let rig = try Rig()
        let snapshot = try json(#"{"structuredContent":{"snapshot_id":"s1","pid":1,"elements":[{"element_token":"s1:7","role":"AXButton","label":"New page"}]}}"#)
        await rig.gate.after("get_window_state", try json(#"{"pid":1}"#), snapshot)
        #expect(rig.gate.describe("click", try json(#"{"element_token":"s1:7"}"#)) == "Clicking New page in Alpha")
        #expect(rig.gate.describe("click", try json(#"{"pid":1,"x":4,"y":5}"#)) == "Clicking in Alpha")
        #expect(rig.gate.describe("hotkey", try json(#"{"pid":1,"keys":["cmd","n"]}"#)) == "Pressing ⌘N")
        #expect(rig.gate.describe("get_window_state", try json(#"{"pid":1,"window_id":3}"#)) == "Reading Alpha")
        #expect(rig.gate.describe("launch_app", try json(#"{"name":"Notes"}"#)) == "Opening Notes")
        #expect(rig.gate.describe("run_steps", try json(#"{"pid":1,"steps":[{"tool":"click","args":{"element_token":"s1:7"}},{"tool":"type_text","args":{"text":"hi"}},{"tool":"hotkey","args":{"keys":["cmd","s"]}}]}"#)) == "Clicking New page in Alpha +2")
        #expect(rig.gate.describe("run_steps", try json(#"{"steps":[]}"#)) == "Running steps")
    }

    @Test func wordingACallNeverMakesItsAppTheTurnsTarget() async throws {
        let rig = try Rig()
        _ = rig.gate.describe("click", try json(#"{"pid":1,"x":4,"y":5}"#))
        await #expect(throws: DriverRefusal.self) { try await rig.call("type_text", #"{"text":"a"}"#) }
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
                                  ("launch_app", #"{"name":"Mail","additional_arguments":["--x"]}"#),
                                  ("run_steps", #"{"pid":1,"steps":[{"tool":"scroll","args":{"direction":"down"}},{"tool":"type_text","args":{"text":"a"}}]}"#)] {
            await #expect(throws: DriverRefusal.self, "\(tool) \(arguments)") { try await rig.call(tool, arguments) }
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
        await #expect(throws: DriverRefusal.self) { try await rig.call("click", #"{"pid":1,"x":1,"y":1}"#) }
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

    @Test func aCursorPositionReadIsNotAudited() async throws {
        let rig = try Rig()
        try await rig.call("get_cursor_position", "{}")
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
        #expect(try await rig.gate.before("click", arguments) == arguments)
        await rig.gate.after("click", arguments, try json(#"{"structuredContent":{"effect":"confirmed"}}"#))
        #expect(rig.log.closed.count == 1 && rig.log.closed[0].hasPrefix("effect=confirmed ms="))
        #expect(try await rig.gate.before("click", arguments) == arguments)
        await rig.gate.after("click", arguments, nil)
        #expect(rig.log.closed.last?.hasPrefix("effect=cancelled ms=") == true)
    }

    // MARK: Blind calls

    private func code(_ rig: Rig, _ tool: String, _ arguments: String) async -> String? {
        do { try await rig.call(tool, arguments); return nil } catch let refusal as DriverRefusal { return refusal.code } catch { return "other" }
    }

    @Test func aKeystrokeWithNoAppOrToRickItselfIsRefusedBeforeItCanReachTheFrontmostApp() async throws {
        let rig = try Rig()
        for (tool, arguments) in [("hotkey", #"{"keys":["cmd","n"]}"#), ("type_text", #"{"text":"a"}"#), ("press_key", #"{"key":"a"}"#), ("run_steps", #"{"steps":[{"tool":"hotkey","args":{"keys":["cmd","n"]}}]}"#)] {
            #expect(await code(rig, tool, arguments) == "missing_target_pid", "\(tool)")
        }
        #expect(await code(rig, "hotkey", #"{"pid":\#(getpid()),"keys":["cmd","n"]}"#) == "own_process")
        #expect(await code(rig, "click", #"{"pid":1,"window_id":0,"x":1,"y":1}"#) == "invalid_window_id")
        #expect(await code(rig, "run_steps", #"{"pid":1,"steps":[{"tool":"hotkey","args":{"keys":["cmd","n"]}}]}"#) == nil)
        #expect(rig.log.verbs == ["hotkey"])
    }

    @Test func everyKeystrokeIsPinnedToOnePidAndAWrongOrProtectedTargetIsRefused() async throws {
        let rig = try Rig()
        let pinned = try await rig.call("run_steps", #"{"steps":[{"tool":"key","args":{"key":"n","modifiers":["cmd"]}},{"tool":"hotkey","pid":1,"keys":["cmd","n"],"timeout_ms":50}],"pid":1}"#)
        let steps = try #require(pinned["steps"]?.array)
        #expect(steps.count == 2 && steps.allSatisfy { $0["args"]?["pid"] == .number(1) } && steps[0]["tool"] == .string("key") && steps[1]["timeout_ms"] == .number(50))
        #expect(try await rig.call("press_key", #"{"pid":1,"app":"alpha","key":"a"}"#)["pid"] == .number(1))
        #expect(await code(rig, "run_steps", #"{"steps":[{"tool":"key","args":{"key":"n"}}]}"#) == "missing_target_pid", "an alias of press_key is gated like press_key")
        #expect(await code(rig, "press_key", #"{"pid":1,"app":"Beta","key":"a"}"#) == "wrong_target")
        #expect(await code(rig, "press_key", #"{"pid":99,"key":"a"}"#) == "target_gone")
        #expect(await code(rig, "press_key", #"{"app":"No Such App","key":"a"}"#) == "app_not_running")
        let snapshot = try json(#"{"structuredContent":{"snapshot_id":"s1","pid":1,"elements":[{"element_token":"s1:7","role":"AXTextField","label":"Name"}]}}"#)
        await rig.gate.after("get_window_state", try json(#"{"pid":1}"#), snapshot)
        #expect(try await rig.call("type_text", #"{"element_token":"s1:7","text":"a"}"#)["pid"] == .number(1))
        #expect(await code(rig, "type_text", #"{"pid":2,"element_token":"s1:7","text":"a"}"#) == "wrong_target")
        for (tool, arguments) in [("type_text", #"{"pid":3,"text":"ls"}"#), ("hotkey", #"{"pid":3,"keys":["cmd","shift","n"]}"#), ("run_steps", #"{"pid":3,"steps":[{"tool":"press_key","args":{"key":"a"}}]}"#)] {
            #expect(await code(rig, tool, arguments) == "protected_target", "\(tool)")
        }
    }

    @Test func aTitleBarControlAndAnUndescribedButtonAreNotPressedBlind() async throws {
        let rig = try Rig()
        let read = try json(#"""
        {"structuredContent":{"snapshot_id":"s1","pid":1,"window_id":9,"elements":[
          {"element_token":"s1:0","role":"AXWindow","frame":{"x":100,"y":100,"w":800,"h":600}},
          {"element_token":"s1:1","role":"AXButton","subrole":"AXCloseButton"}, {"element_token":"s1:2","role":"AXButton","label":"Save"},
          {"element_token":"s1:3","role":"AXButton","frame":{"x":300,"y":400,"w":20,"h":20}}, {"element_token":"s1:4","role":"AXButton"},
          {"element_token":"s1:5","role":"AXButton","frame":{"x":110,"y":110,"w":14,"h":14}}, {"element_token":"s1:6","role":"AXButton","label":"zoom button"}]}}
        """#)
        await rig.gate.after("get_window_state", try json(#"{"pid":1,"window_id":9}"#), read)
        for (token, expected) in [("s1:1", "unlabeled_window_control"), ("s1:5", "unlabeled_window_control"), ("s1:6", "unlabeled_window_control"), ("s1:4", "undescribed_button"), ("s1:2", nil), ("s1:3", nil)] {
            #expect(await code(rig, "click", #"{"element_token":"\#(token)"}"#) == expected, "\(token)")
        }
        #expect(await code(rig, "run_steps", #"{"steps":[{"tool":"click","args":{"element_token":"s1:1"}}]}"#) == "unlabeled_window_control")
    }

    @Test func aMalformedBatchIsRefusedWithEveryFaultAndTheRightShapeAndSpendsNothing() async throws {
        let rig = try Rig(calls: 3)
        let bad = #"{"steps":[{"tool":"invoke_menu","args":{"path":["File"]}},{"tool":"type_text","args":{"text":"a","bogus":1}},{"tool":"click","args":{"x":1,"y":1},"delivery_mode":"foreground"},{"tool":"click","args":{"x":1,"y":1},"expect":[]}],"observe":{}}"#
        do { try await rig.call("run_steps", bad); Issue.record("not refused") } catch let refusal as DriverRefusal {
            #expect(refusal.code == "invalid_batch")
            for part in ["invoke_menu", "bogus", "delivery_mode", "never []", "observe has no window", DriverBatchCheck.example] { #expect(refusal.message.contains(part), "\(part)") }
        }
        let example = DriverBatchCheck.example.replacingOccurrences(of: #""pid":123"#, with: #""pid":1"#)
        #expect(await code(rig, "run_steps", example) == nil && rig.log.verbs == ["click", "type", "observe"])
        #expect(await code(rig, "run_steps", #"{"pid":1,"window_id":2,"steps":[{"wait_for":{"text":"Done"}},{"type_text":{"text":"a"}}],"observe":{}}"#) != "invalid_batch")
    }

    // MARK: Send and submit

    /// Whether the call put a card up in ask-once mode, where nothing but a risky act asks.
    private func asks(_ tool: String, _ arguments: String, after elements: (pid: Int, rows: String)? = nil) async throws -> Bool {
        let rig = try Rig(mode: .askOnce)
        if let elements { try await rig.read(elements.pid, elements.rows) }
        try await rig.call(tool, arguments)
        return !rig.cards.asked.isEmpty
    }

    @Test func anAppsSendChordAsksInThatAppOnlyWhateverItsSpellingAndOrder() async throws {
        #expect(try await asks("hotkey", #"{"pid":4,"keys":["cmd","shift","d"]}"#))
        #expect(try await asks("hotkey", #"{"pid":4,"keys":["Shift","command","D"]}"#))
        #expect(try await asks("press_key", #"{"pid":4,"key":"d","modifiers":["meta","shift"]}"#))
        #expect(try await asks("press_key", #"{"pid":4,"key":"d","modifiers":["cmd","shift","hyper"]}"#), "the driver skips a modifier it does not know")
        #expect(try await asks("press_key", #"{"pid":4,"key":"d","modifiers":["cmd","shift","fn"]}"#), "another modifier held does not hide the send chord")
        #expect(try await asks("press_key", #"{"pid":"4","key":"d","modifiers":["cmd","shift"]}"#), "the driver reads a pid written as a string")
        #expect(try await asks("hotkey", #"{"pid":1,"keys":["cmd","shift","d"]}"#) == false, "Command-Shift-D sends only in a mail client")
        #expect(try await asks("hotkey", #"{"pid":4,"keys":["cmd","d"]}"#) == false)
        #expect(try await asks("hotkey", #"{"pid":1,"keys":["cmd","enter"]}"#), "a shortcut ending in Return asks in every app")
    }

    @Test func returnAsksInAChatAppAndInAMailOrBrowserTextInputButNotElsewhere() async throws {
        #expect(try await asks("press_key", #"{"pid":5,"key":"return"}"#))
        #expect(try await asks("press_key", #"{"pid":5,"key":"kpenter"}"#))
        #expect(try await asks("press_key", #"{"pid":1,"key":"return"}"#) == false)
        #expect(try await asks("press_key", #"{"pid":6,"key":"return"}"#), "a browser control never read counts as a text input")
        let rows = #"{"element_token":"s6:1","role":"AXTextField","label":"Comment"},{"element_token":"s6:2","role":"AXButton","label":"Next"}"#
        #expect(try await asks("press_key", #"{"element_token":"s6:1","key":"return"}"#, after: (6, rows)))
        #expect(try await asks("press_key", #"{"element_token":"s6:2","key":"return"}"#, after: (6, rows)) == false)
    }

    @Test func aReturnWrittenAsABatchStepOrAOneKeyHotkeyIsGatedAsAReturn() async throws {
        #expect(try await asks("run_steps", #"{"pid":5,"steps":[{"tool":"return"}]}"#))
        #expect(try await asks("run_steps", #"{"pid":5,"steps":[{"tool":"hotkey","args":{"keys":"return"}}]}"#))
        #expect(try await asks("run_steps", #"{"pid":5,"steps":[{"tool":"tab"}]}"#) == false)
        #expect(try await asks("run_steps", #"{"pid":5,"steps":[{"return":{}}]}"#), "the {<tool>: args} form of an alias is a call too")
        #expect(try await asks("run_steps", #"{"pid":5,"steps":[{"type":{"text":"hi\n"}}]}"#))
        #expect(try await asks("press_key", #"{"pid":5,"key":"KP_Enter"}"#), "the driver drops _ inside a key name")
        #expect(try await asks("hotkey", #"{"pid":1,"keys":["super","return"]}"#))
        let send = #"{"element_token":"s1:1","role":"AXButton","label":"Send"}"#
        #expect(try await asks("run_steps", #"{"pid":1,"steps":[{"tool":"press","element_token":"s1:1"}]}"#, after: (1, send)), "a press with a target and no key is a click")
        #expect(try await asks("run_steps", #"{"pid":1,"steps":[{"tool":"press","key":null,"element_token":"s1:1"}]}"#, after: (1, send)), "a flat step's null key says nothing")
        #expect(try await asks("run_steps", #"{"pid":1,"steps":[{"tool":"press_key","args":{"key":"tab","modifiers":["hyper"]}},{"tool":"return"}]}"#), "a stray modifier does not hide a Tab")
    }

    @Test func returnAsksInEveryKnownChatAppAndAMailClientsTextInput() async throws {
        #expect(try await asks("press_key", #"{"pid":7,"key":"return"}"#), "Zoom, which has a playbook, sends its chat on Return")
        #expect(try await asks("press_key", #"{"pid":8,"key":"enter"}"#))
        #expect(try await asks("type_text", #"{"pid":7,"element_token":"s7:1","text":"hi\n"}"#, after: (7, #"{"element_token":"s7:1","role":"AXTextArea","label":"Message"}"#)))
        #expect(try await asks("press_key", #"{"pid":9,"key":"return"}"#), "a mail client's control never read counts as a text input")
    }

    @Test func returnOrSpaceRightAfterATabOrArrowAsksAsAPressOfAControlNothingNames() async throws {
        #expect(try await asks("run_steps", #"{"pid":1,"steps":[{"tool":"tab"},{"tool":"space"}]}"#))
        #expect(try await asks("run_steps", #"{"pid":1,"steps":[{"tool":"press_key","args":{"key":"tab","modifiers":["shift"]}},{"tool":"return"}]}"#))
        #expect(try await asks("run_steps", #"{"pid":1,"steps":[{"tool":"press_key","args":{"key":"Down_Arrow"}},{"tool":"return"}]}"#))
        #expect(try await asks("run_steps", #"{"pid":1,"steps":[{"tool":"tab"},{"tool":"hotkey","args":{"keys":["hyper+return"]}}]}"#), "a step's one-key hotkey runs as press_key, which drops the stray modifier")
        #expect(try await asks("run_steps", #"{"pid":1,"steps":[{"tool":"tab"},{"tool":"type_text","args":{"text":"a"}},{"tool":"return"}]}"#) == false, "typed text says the focus is a field")
        #expect(try await asks("run_steps", #"{"pid":1,"steps":[{"tool":"tab"},{"tool":"tab"},{"tool":"press_key","args":{"key":"a"}}]}"#) == false, "only the press after the Tab asks")
        #expect(try await asks("press_key", #"{"pid":1,"key":"space"}"#) == false)
        let body = #"{"element_token":"s1:1","role":"AXTextArea","label":"Body"}"#
        #expect(try await asks("run_steps", #"{"pid":1,"steps":[{"tool":"press_key","args":{"element_token":"s1:1","key":"down"}},{"tool":"return"}]}"#, after: (1, body)) == false, "an arrow in a text area moves its caret")
        let rig = try Rig(mode: .askOnce)
        try await rig.call("press_key", #"{"pid":1,"key":"tab"}"#)
        try await rig.call("get_window_state", #"{"pid":1,"window_id":3}"#)
        try await rig.call("press_key", #"{"pid":1,"key":"return"}"#)
        #expect(rig.cards.asked.count == 1, "the Tab may be the turn's previous act, with a read between")
    }

    @Test func typedTextWithANewlineAsksWhereReturnSendsOrSubmits() async throws {
        #expect(try await asks("type_text", #"{"pid":1,"text":"hi\n"}"#), "an unread control may be a one-line field, where the driver presses Return")
        #expect(try await asks("type_text", #"{"pid":1,"text":"hi"}"#) == false)
        let alpha = #"{"element_token":"s1:1","role":"AXTextArea","label":"Notes"},{"element_token":"s1:2","role":"AXTextField","label":"Name"}"#
        #expect(try await asks("type_text", #"{"element_token":"s1:1","text":"a\nb\n"}"#, after: (1, alpha)) == false, "a newline in an editor is a new line")
        #expect(try await asks("type_text", #"{"element_token":"s1:2","text":"hi\r"}"#, after: (1, alpha)))
        #expect(try await asks("type_text", #"{"element_token":"s5:1","text":"a\nb"}"#, after: (5, #"{"element_token":"s5:1","role":"AXTextArea","label":"Message"}"#)))
        #expect(try await asks("type_text", #"{"element_token":"s6:1","text":"a\nb"}"#, after: (6, #"{"element_token":"s6:1","role":"AXTextArea","label":"Reply"}"#)))
    }

    @Test func typingThenAClickOnAControlTheTurnCannotNameAsksInChatMailAndBrowsers() async throws {
        for pid in [4, 5, 6, 7] {
            let rig = try Rig(mode: .askOnce)
            try await rig.call("type_text", #"{"pid":\#(pid),"text":"the code is 4417"}"#)
            #expect(rig.cards.asked.isEmpty)
            try await rig.call("click", #"{"pid":\#(pid),"x":900,"y":700}"#)
            #expect(rig.cards.asked.count == 1, "pid \(pid): a pixel click on a Send button the turn never read")
            try await rig.call("click", #"{"pid":\#(pid),"x":10,"y":10}"#)
            #expect(rig.cards.asked.count == 1, "pid \(pid): once a card covered a click, what was typed is decided")
        }
        let rig = try Rig(mode: .askOnce)
        try await rig.read(5, #"{"element_token":"s5:1","role":"AXTextArea","label":"Message"},{"element_token":"s5:2","role":"AXButton","label":"Post"},{"element_token":"s5:3","role":"AXButton","label":"Bold"}"#)
        try await rig.call("type_text", #"{"element_token":"s5:1","text":"hi"}"#)
        try await rig.call("click", #"{"element_token":"s5:3"}"#)
        #expect(rig.cards.asked.isEmpty, "a control the turn read that does not post")
        try await rig.call("click", #"{"element_token":"s5:2"}"#)
        #expect(rig.cards.asked.count == 1, "a button that posts what was typed")
        #expect(try await asks("run_steps", #"{"pid":6,"steps":[{"tool":"type_text","args":{"text":"hi"}},{"tool":"click","args":{"x":5,"y":5}}]}"#), "within one batch too")
        for paste in [("hotkey", #"{"pid":5,"keys":["cmd","v"]}"#), ("press_key", #"{"pid":5,"key":"v","modifiers":["cmd","shift"]}"#), ("invoke_menu", #"{"pid":5,"path":["Edit","Paste"]}"#)] {
            let pasted = try Rig(mode: .askOnce)
            try await pasted.call(paste.0, paste.1)
            #expect(pasted.cards.asked.isEmpty)
            try await pasted.call("click", #"{"pid":5,"x":900,"y":700}"#)
            #expect(pasted.cards.asked.count == 1, "\(paste.0): a paste puts in text the turn never typed, so a pixel click on Send after it asks")
        }
        let plain = try Rig(mode: .askOnce)
        try await plain.call("type_text", #"{"pid":1,"text":"hi"}"#)
        try await plain.call("click", #"{"pid":1,"x":9,"y":9}"#)
        #expect(plain.cards.asked.isEmpty, "an app with no Send to press")
        let untyped = try Rig(mode: .askOnce)
        try await untyped.call("click", #"{"pid":5,"x":9,"y":9}"#)
        #expect(untyped.cards.asked.isEmpty, "nothing typed, nothing to send")
    }

    // MARK: Takeover

    @Test func afterATakeoverAnActIsRefusedUntilTheScreenIsReadAgain() async throws {
        let rig = try Rig()
        try await rig.call("click", #"{"pid":1,"x":1,"y":1}"#)
        rig.takeover.pause(for: .click(owner: 1))
        #expect(await code(rig, "click", #"{"pid":1,"x":1,"y":1}"#) == "observe_first")
        #expect(await code(rig, "run_steps", #"{"pid":1,"steps":[{"tool":"press_key","args":{"key":"a"}}]}"#) == "observe_first")
        try await rig.call("get_window_state", #"{"pid":1,"window_id":3}"#)
        try await rig.read(1, "")
        #expect(await code(rig, "click", #"{"pid":1,"x":1,"y":1}"#) == nil)
    }

    @Test func reachingTheApprovalCardOfAForegroundTurnIsNoTakeoverAndAllowGoesThrough() async throws {
        let rig = try Rig(mode: .askOnce)
        try await rig.call("click", #"{"pid":5,"x":1,"y":1,"delivery_mode":"foreground"}"#)
        rig.cards.meanwhile = { for input: Takeover.Input in [.move, .scroll, .click(owner: 5), .click(owner: nil), .key(target: 4)] { rig.takeover.pause(for: input) } }
        #expect(await code(rig, "press_key", #"{"pid":5,"key":"return"}"#) == nil)
        #expect(rig.cards.asked.count == 1 && rig.takeover.generation == 0)
        rig.takeover.pause(for: .move)
        #expect(rig.takeover.generation == 1, "once the card is answered, the hand counts again")
    }

    @Test func aKeyTypedIntoTheDrivenAppWhileTheCardWaitsIsATakeover() async throws {
        let rig = try Rig(mode: .askOnce)
        try await rig.call("click", #"{"pid":5,"x":1,"y":1,"delivery_mode":"foreground"}"#)
        rig.cards.meanwhile = { rig.takeover.pause(for: .key(target: 5)) }
        #expect(await code(rig, "press_key", #"{"pid":5,"key":"return"}"#) == "observe_first")
    }

    @Test func inputAimedAtAnotherAppDoesNotPauseABackgroundTurn() async throws {
        let rig = try Rig()
        try await rig.call("click", #"{"pid":1,"x":1,"y":1}"#)
        rig.takeover.pause(for: .key(target: 4))
        rig.takeover.pause(for: .move)
        #expect(await code(rig, "click", #"{"pid":1,"x":1,"y":1}"#) == nil)
    }
}
