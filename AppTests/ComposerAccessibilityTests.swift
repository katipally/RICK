@testable import Rick
import AppKit
import RChat
import RHome
import RStore
import SwiftUI
import XCTest

/// The composer in a hosting view, read the way VoiceOver reads it: Rick's mark beside the field is decorative and stays out of the tree while the field shows.
@MainActor
final class ComposerAccessibilityTests: XCTestCase {
    private struct Probe: View {
        let chat: ChatStore
        var voice: VoiceController?
        var state = PillState.composer
        var stoppable = false
        var onStop: () -> Void = {}
        var body: some View {
            NotchComposer(chat: chat, voice: voice, state: state, width: 504, stoppable: stoppable, onStop: onStop)
                .padding(20)
                .frame(width: 560, height: 120)
        }
    }

    private func roles(under node: Any, depth: Int = 0) -> [String] {
        guard depth < 60, let object = node as? NSObject else { return [] }
        func attribute(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        let label = ["accessibilityTitle", "accessibilityLabel"].compactMap { attribute($0) as? String }.first ?? ""
        let own = String(repeating: " ", count: depth) + "\(attribute("accessibilityRole") as? String ?? "") [\(label)]"
        return [own] + (attribute("accessibilityChildren") as? [Any] ?? []).flatMap { roles(under: $0, depth: depth + 1) }
    }

    private func elements(under node: Any, depth: Int = 0) -> [NSObject] {
        guard depth < 60, let object = node as? NSObject else { return [] }
        let children = object.responds(to: NSSelectorFromString("accessibilityChildren")) ? object.perform(NSSelectorFromString("accessibilityChildren"))?.takeUnretainedValue() as? [Any] : nil
        return [object] + (children ?? []).flatMap { elements(under: $0, depth: depth + 1) }
    }

    private func label(of element: NSObject) -> String {
        ["accessibilityTitle", "accessibilityLabel"].compactMap { name in
            element.responds(to: NSSelectorFromString(name)) ? element.perform(NSSelectorFromString(name))?.takeUnretainedValue() as? String : nil
        }.first ?? ""
    }

    private func buttons(in tree: [NSObject]) -> [NSObject] {
        tree.filter { ($0.responds(to: NSSelectorFromString("accessibilityRole")) ? $0.perform(NSSelectorFromString("accessibilityRole"))?.takeUnretainedValue() as? String : nil) == "AXButton" }
    }

    /// Turns on the accessibility tree VoiceOver reads, for this test only: left on, it changes how later tests in the process lay out.
    private func readAsVoiceOverDoes() {
        let enhance = NSSelectorFromString("accessibilitySetEnhancedUserInterfaceAttribute:")
        NSApp.perform(enhance, with: NSNumber(value: true))
        addTeardownBlock { NSApp.perform(enhance, with: NSNumber(value: false)) }
    }

    /// The composer hosted as VoiceOver reads it, settled for `seconds`.
    private func tree(state: PillState = .composer, stoppable: Bool = false, voice: VoiceController? = nil, onStop: @escaping () -> Void = {}) async throws -> [NSObject] {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("rkx" + UUID().uuidString.prefix(6), isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        let host = NSHostingView(rootView: Probe(chat: chat, voice: voice, state: state, stoppable: stoppable, onStop: onStop))
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 120)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        window.orderFrontRegardless()
        addTeardownBlock { window.orderOut(nil); window.contentView = nil }
        readAsVoiceOverDoes()
        let end = Date.now.addingTimeInterval(1.5)
        while Date.now < end { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
        return (host.accessibilityChildren() ?? []).flatMap { elements(under: $0) }
    }

    private func endButtonLabel(voice: VoiceController?) async throws -> String? {
        try await buttons(in: tree(voice: voice)).last.map(label(of:))
    }

    func testTheEndButtonIsNamedByItsActionAndTheGlyphLeavesTheTree() async throws {
        let voice = VoiceController(makeEngine: { fatalError("not started") }, send: { _ in true })
        let dictate = try await endButtonLabel(voice: voice)
        XCTAssertEqual(dictate, "Talk", "the mic glyph's own name must not replace the button's")
    }

    func testTheEndButtonsGlyphAndNameAlwaysComeFromOneAction() {
        for stoppable in [false, true] {
            for canSend in [false, true] {
                for hasVoice in [false, true] {
                    let action = EndAction(stoppable: stoppable, canSend: canSend, hasVoice: hasVoice)
                    let name = Mirror(reflecting: action.label).children.first { $0.label == "key" }?.value as? String
                    XCTAssertEqual(["stop.fill": "Stop", "mic.fill": "Talk", "arrow.up": "Send message"][action.symbol], name)
                }
            }
        }
        XCTAssertEqual(EndAction(stoppable: true, canSend: false, hasVoice: true), .stop)
        XCTAssertEqual(EndAction(stoppable: false, canSend: false, hasVoice: true), .dictate)
        XCTAssertEqual(EndAction(stoppable: true, canSend: true, hasVoice: true), .send)
        XCTAssertEqual(EndAction(stoppable: false, canSend: false, hasVoice: false), .send)
    }

    func testWhileSomethingCanBeStoppedTheEndButtonIsStopWithoutHoverAndItStops() async throws {
        for voice in [VoiceController(makeEngine: { fatalError("not started") }, send: { _ in true }), nil] {
            var stops = 0
            let nodes = try await tree(stoppable: true, voice: voice, onStop: { stops += 1 })
            let end = try XCTUnwrap(buttons(in: nodes).last, "voice \(voice == nil ? "off" : "on")")
            XCTAssertEqual(label(of: end), "Stop")
            _ = end.perform(NSSelectorFromString("accessibilityPerformPress"))
            XCTAssertEqual(stops, 1, "pressing Stop through assistive tech stops the run, not dictation or a send")
        }
    }

    func testPressingTheEndButtonWithNothingToStopStillDictates() async throws {
        var stops = 0
        let nodes = try await tree(stoppable: false, voice: VoiceController(makeEngine: { fatalError("not started") }, send: { _ in true }), onStop: { stops += 1 })
        XCTAssertEqual(buttons(in: nodes).last.map(label(of:)), "Talk")
        XCTAssertEqual(stops, 0)
    }

    func testOnlyOneButtonOccupiesAnyFrameAtRest() async throws {
        let nodes = try await tree(stoppable: true, voice: VoiceController(makeEngine: { fatalError("not started") }, send: { _ in true }))
        let frames = buttons(in: nodes).map { ($0 as? NSAccessibilityElementProtocol)?.accessibilityFrame() ?? .zero }
        XCTAssertEqual(frames.count, 2, "Attach and the end button")
        XCTAssertEqual(Set(frames.map { "\($0)" }).count, frames.count, "no two buttons share a frame")
    }

    func testButtonsMergedIntoARunningPillLeaveTheTree() async throws {
        for state in [PillState.thinking, .working, .replying, .speaking] {
            let names = try await buttons(in: tree(state: state, stoppable: true, voice: VoiceController(makeEngine: { fatalError("not started") }, send: { _ in true }))).map(label(of:))
            XCTAssertFalse(names.contains { ["Attach files", "Talk", "Send message"].contains($0) }, "\(state): \(names)")
            XCTAssertEqual(names.filter { $0 == "Stop" }.count, 0, "\(state): the collapsed end button is not a second Stop on the pill's frame")
        }
    }

    func testTheFieldsMarkStaysOutOfTheTreeWhileTheFieldShows() async throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("rkx" + UUID().uuidString.prefix(6), isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        let host = NSHostingView(rootView: Probe(chat: chat))
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 120)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        window.orderFrontRegardless()
        addTeardownBlock { window.orderOut(nil); window.contentView = nil }
        readAsVoiceOverDoes()
        let end = Date.now.addingTimeInterval(1.5)
        while Date.now < end { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
        let tree = (host.accessibilityChildren() ?? []).flatMap { roles(under: $0) }
        XCTAssertEqual(tree.map { $0.trimmingCharacters(in: .whitespaces) }, ["AXButton [Attach files]", "AXScrollArea []", "AXTextArea [Message to Rick]", "AXButton [Send message]"], tree.joined(separator: "\n"))
    }
}
