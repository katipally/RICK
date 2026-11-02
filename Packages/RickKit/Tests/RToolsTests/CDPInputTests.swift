import Foundation
import RChat
import Testing
@testable import RTools

/// A scripted browser behind a real `CDPConnection`: window 1000x800, page viewport 1000x700, so the toolbar is the top 100 points.
private final class Commands: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [[String: Any]] = []
    func add(_ command: [String: Any]) { lock.lock(); all.append(command); lock.unlock() }
    var methods: [String] { lock.lock(); defer { lock.unlock() }; return all.compactMap { $0["method"] as? String } }
    func params(_ method: String) -> [[String: Any]] { lock.lock(); defer { lock.unlock() }; return all.filter { $0["method"] as? String == method }.compactMap { $0["params"] as? [String: Any] } }
    var sessions: Set<String> { lock.lock(); defer { lock.unlock() }; return Set(all.compactMap { $0["sessionId"] as? String }) }
}

private func scripted(_ commands: Commands) -> CDPInput {
    let (stream, continuation) = AsyncStream<Data>.makeStream()
    let link = CDPLink(send: { data in
        let command = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        commands.add(command)
        let result: [String: Any] = switch command["method"] as! String {
        case "Browser.getWindowForTarget": ["bounds": ["width": 1000, "height": 800]]
        case "Page.getLayoutMetrics": ["cssVisualViewport": ["clientWidth": 1000, "clientHeight": 700]]
        default: [:]
        }
        continuation.yield(try JSONSerialization.data(withJSONObject: ["id": command["id"]!, "result": result]))
    }, incoming: stream)
    return CDPInput(connection: CDPConnection(link), tab: "T1", session: "S1")
}

private func numbers(_ list: [[String: Any]], _ key: String) -> [Double] { list.compactMap { ($0[key] as? NSNumber)?.doubleValue } }

struct CDPInputTests {
    @Test func aClickBecomesMouseEventsOnThePageWithoutTheToolbarOffset() async throws {
        let commands = Commands()
        let outcome = try await scripted(commands).deliver(.click(x: 300, y: 250, right: false, count: 1))
        #expect(outcome == .delivered)
        let mouse = commands.params("Input.dispatchMouseEvent")
        #expect(mouse.compactMap { $0["type"] as? String } == ["mouseMoved", "mousePressed", "mouseReleased"])
        #expect(numbers(mouse, "x") == [300, 300, 300] && numbers(mouse, "y") == [150, 150, 150])
        #expect(mouse.compactMap { $0["button"] as? String } == ["none", "left", "left"])
        #expect(commands.sessions == ["S1"])
    }

    @Test func aDoubleRightClickCountsAndUsesTheRightButton() async throws {
        let commands = Commands()
        _ = try await scripted(commands).deliver(.click(x: 10, y: 120, right: true, count: 2))
        let mouse = commands.params("Input.dispatchMouseEvent")
        #expect(mouse.compactMap { $0["type"] as? String } == ["mouseMoved", "mousePressed", "mouseReleased", "mousePressed", "mouseReleased"])
        #expect(numbers(mouse, "clickCount") == [0, 1, 1, 2, 2] && mouse.dropFirst().allSatisfy { $0["button"] as? String == "right" })
    }

    @Test func aPointOnTheToolbarOrOutsideThePageSendsNothing() async throws {
        for (x, y) in [(300.0, 50.0), (300.0, 99.9), (-5.0, 400.0), (300.0, 900.0), (1200.0, 400.0)] {
            let commands = Commands()
            let outcome = try await scripted(commands).deliver(.click(x: x, y: y, right: false, count: 1))
            guard case .skipped(let reason) = outcome else { Issue.record("(\(x), \(y)) must be skipped"); continue }
            #expect(reason.contains("toolbar") && !commands.methods.contains { $0.hasPrefix("Input.") })
        }
    }

    @Test func scrollTypingAndKeysGoToThePageAsInputEvents() async throws {
        let commands = Commands()
        let page = scripted(commands)
        _ = try await page.deliver(.scroll(x: 200, y: 300, deltaY: 120))
        #expect(numbers(commands.params("Input.dispatchMouseEvent"), "deltaY") == [120])
        _ = try await page.deliver(.type("hello", x: nil, y: nil))
        #expect(commands.params("Input.insertText").compactMap { $0["text"] as? String } == ["hello"])
        _ = try await page.deliver(.type("aimed", x: 100, y: 200))
        #expect(commands.params("Input.dispatchMouseEvent").compactMap { $0["type"] as? String }.contains("mousePressed"))
        _ = try await page.deliver(.key("return", modifiers: []))
        let keys = commands.params("Input.dispatchKeyEvent")
        #expect(keys.compactMap { $0["type"] as? String } == ["keyDown", "keyUp"] && keys.first?["key"] as? String == "Enter" && keys.first?["text"] as? String == "\r")
        _ = try await page.deliver(.key("a", modifiers: ["ctrl"]))
        let chord = commands.params("Input.dispatchKeyEvent").suffix(2)
        #expect(chord.allSatisfy { $0["modifiers"] as? Int == 2 && $0["text"] == nil })
    }

    @Test func anUnknownKeyOrAnOffPageTypingPointSendsNothing() async throws {
        let commands = Commands()
        let page = scripted(commands)
        #expect(try await page.deliver(.key("f13", modifiers: [])) == .skipped("f13 is not a key the page input can send."))
        guard case .skipped = try await page.deliver(.type("x", x: 10, y: 10)) else { Issue.record("must skip"); return }
        #expect(!commands.methods.contains { $0.hasPrefix("Input.") })
    }

    @Test func rickCanOnlyReachABrowserItLaunchedAndNeverStartsOneForInput() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "rick-cdpinput-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = ChromiumBrowser(root: root.appending(path: "browser"), wantsRealProfile: { false }, support: root, applications: [root], extraArguments: [], displays: { [] }, idleLimit: .seconds(60))
        #expect(await browser.processID == nil)
        #expect(try await browser.deliver(.click(x: 1, y: 1, right: false, count: 1)) == .skipped("Rick's browser is not running."))
        #expect(await browser.processID == nil)
    }
}
