import ApplicationServices
import CoreGraphics
import Foundation
import os
@testable import RChat
@testable import RComputer

/// A scripted accessibility tree for the computer driver. It records every write and action so a test can see what was sent.
final class FakeComputerElement: ComputerElement, @unchecked Sendable {
    private struct State {
        var info = UINode()
        var actionNames: [String] = []
        var helpText = ""
        var control = ControlState()
        var kids: [FakeComputerElement] = []
        var related: [String: FakeComputerElement] = [:]
        var lists: [String: [FakeComputerElement]] = [:]
        var settable: Set<String> = []
        var window: Int?
        var attributes: [String: String] = [:]
        var performResult = ElementOutcome.done
        var writeResult = ElementOutcome.done
        var performed: [String] = []
        var writes: [String: String] = [:]
        var onPerform: (@Sendable (String) -> Void)?
        var insertsText = false
        var selection: NSRange?
        var fonts: [FontRun]?
        /// Whether a write to the selection sticks, as a native text view's does.
        var keepsSelection = true
        var selected: [NSRange] = []
        /// A window that keeps its own limits: the largest size it takes, and whether it ignores position and size writes altogether.
        var sizeCap: CGSize?
        var ignoresFrame = false
        /// Position and size writes in the order they came, as `x,y` and `WxH`.
        var frameWrites: [String] = []
        /// Frame reads before a size write takes effect, as TextEdit applies one late. A position write in that time loses it.
        var sizeLagReads = 0
        var pendingSize: (size: CGSize, reads: Int)?
        /// Size writes dropped outright before one is taken.
        var droppedSizeWrites = 0
        /// Size writes the app cuts short, landing 218 points under the height asked for, as one that clamps while its layout is changing.
        var shortSizeWrites = 0

        mutating func resize(to size: CGSize) {
            guard !ignoresFrame, let frame = info.frame else { return }
            info.frame = CGRect(origin: frame.origin, size: CGSize(width: min(size.width, sizeCap?.width ?? size.width), height: min(size.height, sizeCap?.height ?? size.height)))
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(_ role: String, _ title: String = "", value: String = "", description: String = "", identifier: String = "", actions: [String] = [],
         frame: CGRect? = nil, enabled: Bool = true, subrole: String = "", window: Int? = nil, _ children: [FakeComputerElement] = []) {
        state.withLock {
            $0.info = UINode(role: role, subrole: subrole, title: title, value: value, desc: description, identifier: identifier, enabled: enabled, frame: frame)
            $0.actionNames = actions
            $0.kids = children
            $0.window = window
            $0.attributes[kAXValueAttribute] = value
        }
    }

    func edit(_ change: @Sendable (inout UINode) -> Void) { state.withLock { change(&$0.info) } }
    func setControl(_ control: ControlState) { state.withLock { $0.control = control } }
    func setSettable(_ names: Set<String>) { state.withLock { $0.settable = names } }
    func setRelated(_ attribute: String, _ element: FakeComputerElement) { state.withLock { $0.related[attribute] = element } }
    func setList(_ attribute: String, _ list: [FakeComputerElement]) { state.withLock { $0.lists[attribute] = list } }
    func setAttribute(_ attribute: String, _ text: String) { state.withLock { $0.attributes[attribute] = text } }
    func setHelp(_ text: String) { state.withLock { $0.helpText = text } }
    func setPerformResult(_ outcome: ElementOutcome) { state.withLock { $0.performResult = outcome } }
    func setWriteResult(_ outcome: ElementOutcome) { state.withLock { $0.writeResult = outcome } }
    /// Makes a write to `AXSelectedText` land in `AXValue`, as a native text field does.
    func setInsertsText(_ on: Bool) { state.withLock { $0.insertsText = on } }
    /// A text view: its selection and the fonts it reports, which `setSettable([kAXSelectedTextRangeAttribute])` lets a write change.
    func setText(selection: NSRange, fonts: [FontRun], keepsSelection: Bool = true) {
        state.withLock { $0.selection = selection; $0.fonts = fonts; $0.keepsSelection = keepsSelection; $0.attributes["AXNumberOfCharacters"] = String(fonts.reduce(0) { $0 + $1.length }) }
    }
    var selected: [NSRange] { state.withLock { $0.selected } }
    func setFrameLimits(sizeCap: CGSize? = nil, ignoresFrame: Bool = false) { state.withLock { $0.sizeCap = sizeCap; $0.ignoresFrame = ignoresFrame } }
    /// A window that applies a size only after `reads` reads of its frame, and that loses it when a position is written first; the first `dropped` size writes are lost outright.
    func setSizeLag(reads: Int, dropped: Int = 0, short: Int = 0) { state.withLock { $0.sizeLagReads = reads; $0.droppedSizeWrites = dropped; $0.shortSizeWrites = short } }
    var frameWrites: [String] { state.withLock { $0.frameWrites } }
    func onPerform(_ hook: @escaping @Sendable (String) -> Void) { state.withLock { $0.onPerform = hook } }
    var performed: [String] { state.withLock { $0.performed } }
    var writes: [String: String] { state.withLock { $0.writes } }
    var info: UINode { state.withLock { $0.info } }

    func node() -> UINode {
        state.withLock { state in
            if var pending = state.pendingSize {
                pending.reads -= 1
                if pending.reads <= 0 { state.resize(to: pending.size); state.pendingSize = nil } else { state.pendingSize = pending }
            }
            return state.info
        }
    }
    func actions() -> [String] { state.withLock { $0.actionNames } }
    func help() -> String { state.withLock { $0.helpText } }
    func controlState() -> ControlState { state.withLock { $0.control } }

    func elements(_ attribute: String) -> [any ComputerElement] {
        state.withLock { attribute == kAXChildrenAttribute ? $0.kids : ($0.lists[attribute] ?? []) }
    }

    func element(_ attribute: String) -> (any ComputerElement)? { state.withLock { $0.related[attribute] } }
    func text(_ attribute: String) -> String? { state.withLock { $0.attributes[attribute] } }
    func isSettable(_ attribute: String) -> Bool { state.withLock { $0.settable.contains(attribute) } }

    func perform(_ action: String) -> ElementOutcome {
        let (outcome, hook) = state.withLock { state -> (ElementOutcome, (@Sendable (String) -> Void)?) in
            state.performed.append(action)
            return (state.performResult, state.onPerform)
        }
        hook?(action)
        return outcome
    }

    func write(_ attribute: String, text: String) -> ElementOutcome {
        state.withLock { state in
            guard state.writeResult == .done else { return state.writeResult }
            state.writes[attribute] = text
            if attribute == kAXValueAttribute || attribute == kAXMinimizedAttribute || attribute == "AXFullScreen" { state.attributes[attribute] = text }
            if attribute == kAXSelectedTextAttribute, state.insertsText { state.attributes[kAXValueAttribute, default: ""] += text }
            return .done
        }
    }

    func write(_ attribute: String, number: Double) -> ElementOutcome { write(attribute, text: number == number.rounded() ? String(Int(number)) : String(number)) }
    func write(_ attribute: String, flag: Bool) -> ElementOutcome { write(attribute, text: flag ? "1" : "0") }

    func write(_ attribute: String, point: CGPoint) -> ElementOutcome {
        state.withLock { state in
            guard state.writeResult == .done else { return state.writeResult }
            state.writes[attribute] = "\(Int(point.x)),\(Int(point.y))"
            state.frameWrites.append("\(Int(point.x)),\(Int(point.y))")
            state.pendingSize = nil
            if !state.ignoresFrame, let frame = state.info.frame { state.info.frame = CGRect(origin: point, size: frame.size) }
            return .done
        }
    }

    func write(_ attribute: String, size: CGSize) -> ElementOutcome {
        state.withLock { state in
            guard state.writeResult == .done else { return state.writeResult }
            state.writes[attribute] = "\(Int(size.width))x\(Int(size.height))"
            state.frameWrites.append("\(Int(size.width))x\(Int(size.height))")
            if state.droppedSizeWrites > 0 { state.droppedSizeWrites -= 1 }
            else if state.sizeLagReads > 0 { state.pendingSize = (size, state.sizeLagReads) }
            else if state.shortSizeWrites > 0 { state.shortSizeWrites -= 1; state.resize(to: CGSize(width: size.width, height: size.height - 218)) }
            else { state.resize(to: size) }
            return .done
        }
    }
    var windowID: Int? { state.withLock { $0.window } }
    func textSelection() -> NSRange? { state.withLock { $0.selection } }
    func fontRuns(in range: NSRange) -> [FontRun]? { state.withLock { $0.fonts } }
    func select(_ range: NSRange) -> ElementOutcome {
        state.withLock { state in
            guard state.writeResult == .done else { return state.writeResult }
            state.selected.append(range)
            if state.keepsSelection { state.selection = range }
            return .done
        }
    }
    func isSame(as other: any ComputerElement) -> Bool { (other as? FakeComputerElement) === self }
}

struct FakeComputerAX: ComputerAX {
    var trusted = true
    var apps: [pid_t: FakeComputerElement] = [:]
    var isTrusted: Bool { trusted }
    func application(pid: pid_t) -> any ComputerElement { apps[pid] ?? FakeComputerElement("AXApplication") }
}
