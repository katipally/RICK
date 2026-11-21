import ApplicationServices
import Foundation
import os
@testable import RChat
@testable import RComputer

/// A scripted accessibility tree for the readers of Rick's own tree walks.
final class FakeComputerElement: ComputerElement, @unchecked Sendable {
    private struct State {
        var info = UINode()
        var kids: [FakeComputerElement] = []
        var related: [String: FakeComputerElement] = [:]
        var lists: [String: [FakeComputerElement]] = [:]
        var attributes: [String: String] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(_ role: String, _ title: String = "", value: String = "", description: String = "", identifier: String = "", _ children: [FakeComputerElement] = []) {
        state.withLock {
            $0.info = UINode(role: role, title: title, value: value, desc: description, identifier: identifier)
            $0.kids = children
            $0.attributes[kAXValueAttribute] = value
        }
    }

    func setList(_ attribute: String, _ list: [FakeComputerElement]) { state.withLock { $0.lists[attribute] = list } }
    func setAttribute(_ attribute: String, _ text: String) { state.withLock { $0.attributes[attribute] = text } }

    func node() -> UINode { state.withLock { $0.info } }

    func elements(_ attribute: String) -> [any ComputerElement] {
        state.withLock { attribute == kAXChildrenAttribute ? $0.kids : ($0.lists[attribute] ?? []) }
    }

    func element(_ attribute: String) -> (any ComputerElement)? { state.withLock { $0.related[attribute] } }
    func text(_ attribute: String) -> String? { state.withLock { $0.attributes[attribute] } }
    func isSettable(_ attribute: String) -> Bool { false }
    func write(_ attribute: String, text: String) -> ElementOutcome { .unsupported }
    func write(_ attribute: String, flag: Bool) -> ElementOutcome { .unsupported }
}
