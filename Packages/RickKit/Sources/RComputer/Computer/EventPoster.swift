import CoreGraphics
import Foundation
import RChat

/// Builds the events of one call, stamps each for its window and process, and hands it to the sink, which can only reach that one process.
/// One poster belongs to one call, so its state needs no lock.
final class EventPoster {
    let pid: pid_t
    let window: Int
    /// Field 58: the same id on every event of a gesture, so WindowServer and Chromium treat them as one.
    let gesture: Int64
    /// Modifiers every mouse event carries. A source made from the HID state inherits held keys, so the flags are always written, even when empty.
    var flags = CGEventFlags()
    private let sink: any PidEventSink
    private let skyLight: SkyLightSymbols
    private let source: CGEventSource
    private var publicRoute = false

    /// Throws a refusal when the system will not make an event source, which leaves nothing to send.
    init(sink: any PidEventSink, skyLight: SkyLightSymbols, pid: pid_t, window: Int) throws {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw ComputerRefusal("background_unavailable", "The system would not create an event source, so nothing was sent.")
        }
        self.sink = sink; self.skyLight = skyLight; self.source = source; self.pid = pid; self.window = window
        gesture = Int64(DispatchTime.now().uptimeNanoseconds & 0x3FFF_FFFF)
    }

    /// How the events travelled, for the reply.
    var evidence: [String: JSONValue] { ["event_route": .string(publicRoute ? "public_per_pid" : "skylight_per_pid")] }

    func mouse(_ step: PointerStep) throws {
        let type: CGEventType
        switch step.kind {
        case .move: type = .mouseMoved
        case .down: type = .leftMouseDown
        case .up: type = .leftMouseUp
        case .drag: type = .leftMouseDragged
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: step.point, mouseButton: .left) else {
            throw ComputerRefusal("background_unavailable", "A mouse event could not be created, so the gesture was not completed.")
        }
        // Phase, click state, button, subtype, the target pid (Chromium's synthetic-event filter), the window routing triple and the gesture id.
        skyLight.stamp(event, fields: routing([(0, step.phase), (1, step.clickState), (3, 0), (7, step.subtype)]), windowLocation: step.point)
        event.flags = flags
        post(event, authenticated: false)
    }

    func wheel(vertical: Int32, horizontal: Int32, at point: CGPoint) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0) else {
            throw ComputerRefusal("background_unavailable", "A scroll event could not be created, so nothing was sent.")
        }
        // The renderer hit-tests the wheel at the event's own location.
        event.location = point
        skyLight.stamp(event, fields: routing([]), windowLocation: point)
        event.flags = flags
        post(event, authenticated: false)
    }

    func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, text: String?) throws {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
            throw ComputerRefusal("background_unavailable", "A key event could not be created, so nothing was sent.")
        }
        if let text {
            let units = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        event.flags = flags
        post(event, authenticated: true)
    }

    private func routing(_ fields: [(UInt32, Int64)]) -> [(field: UInt32, value: Int64)] {
        var all = fields.map { (field: $0.0, value: $0.1) }
        all.append((field: 40, value: Int64(pid)))
        if window != 0 { all += [51, 91, 92].map { (field: UInt32($0), value: Int64(window)) } }
        all.append((field: 58, value: gesture))
        return all
    }

    private func post(_ event: CGEvent, authenticated: Bool) {
        if sink.post(event, to: pid, authenticated: authenticated) == .publicAPI { publicRoute = true }
    }
}
