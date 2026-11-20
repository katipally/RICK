import CoreGraphics
import Foundation
import RChat

/// Builds the events of one call and hands them to the system HID tap through `real`, typing on the user's own keyboard and, for a `pointer` poster, moving the user's own pointer.
/// Each event is tagged as Rick's own and is only posted while the user has not taken over.
/// One poster belongs to one call, so its state needs no lock.
final class EventPoster {
    /// Modifiers every mouse event carries. A source made from the HID state inherits held keys, so the flags are always written, even when empty.
    var flags = CGEventFlags()
    /// Set while an action runs; every event asks it first.
    var takeover: TakeoverCheck?
    private let source: CGEventSource
    private let real: any RealPointerHost
    private let pointer: Bool
    /// Key codes of Command, Shift, Caps Lock, Option, Control and Function, whose presses the hardware reports as flag changes.
    private static let modifierCodes: Set<CGKeyCode> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    /// Throws a refusal when the system will not make an event source, which leaves nothing to send.
    init(real: any RealPointerHost, pointer: Bool = false) throws {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw ComputerRefusal("background_unavailable", "The system would not create an event source, so nothing was sent.")
        }
        self.source = source; self.real = real; self.pointer = pointer
    }

    /// How the events travelled, for the reply.
    var evidence: [String: JSONValue] { ["event_route": .string(pointer ? "hardware_pointer" : "hid_tap")] }

    /// `checked` false is for releasing what an aborted action holds, which must go out even after the user took over.
    func mouse(_ step: PointerStep, checked: Bool = true) throws {
        let type: CGEventType
        let right = step.button == 1
        switch step.kind {
        case .move: type = .mouseMoved
        case .down: type = right ? .rightMouseDown : .leftMouseDown
        case .up: type = right ? .rightMouseUp : .leftMouseUp
        case .drag: type = right ? .rightMouseDragged : .leftMouseDragged
        }
        // The user's pointer stops at the edge of the displays, so the takeover check compares against where it will be, not where the plan aimed.
        let landing = real.onScreen(step.point)
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: landing, mouseButton: right ? .right : .left) else {
            throw ComputerRefusal("background_unavailable", "A mouse event could not be created, so the gesture was not completed.")
        }
        if checked { try takeover?.check() }
        event.setIntegerValueField(.mouseEventClickState, value: step.clickState)
        event.setIntegerValueField(.eventSourceUserData, value: RickInputTag.value)
        event.flags = flags
        real.post(event)
        takeover?.posted(landing)
    }

    func wheel(vertical: Int32, horizontal: Int32, at point: CGPoint) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0) else {
            throw ComputerRefusal("background_unavailable", "A scroll event could not be created, so nothing was sent.")
        }
        // The renderer hit-tests the wheel at the event's own location.
        event.location = point
        event.flags = flags
        try takeover?.check()
        event.setIntegerValueField(.eventSourceUserData, value: RickInputTag.value)
        real.post(event)
    }

    func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, text: String?, checked: Bool = true) throws {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
            throw ComputerRefusal("background_unavailable", "A key event could not be created, so nothing was sent.")
        }
        if let text {
            let units = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        event.flags = flags
        if checked { try takeover?.check() }
        if Self.modifierCodes.contains(code) { event.type = .flagsChanged }
        event.setIntegerValueField(.eventSourceUserData, value: RickInputTag.value)
        real.post(event)
    }
}
