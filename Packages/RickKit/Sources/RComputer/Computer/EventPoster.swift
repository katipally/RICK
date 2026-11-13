import CoreGraphics
import Foundation
import RChat

/// Builds the events of one call, stamps each for its window and process, and hands it to the sink, which can only reach that one process.
/// With a `real` host, pointer and key events skip the stamping and go to the system HID tap instead, moving the user's own pointer and typing on their keyboard.
/// Each real event is tagged as Rick's own and is only posted while the user has not taken over.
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
    private let real: (any RealPointerHost)?
    /// The window's top-left on screen, which the window location is measured from where WindowServer takes it window-local.
    private let origin: CGPoint?
    private let windowLocal: Bool
    private var publicRoute = false
    /// Set while a real action runs; every real event asks it first.
    var takeover: TakeoverCheck?
    /// Key codes of Command, Shift, Caps Lock, Option, Control and Function, whose presses the hardware reports as flag changes.
    private static let modifierCodes: Set<CGKeyCode> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    /// macOS 27 passes the window-location stamp of a pid-routed event to the target as its window-local point, so a screen point lands shifted by the window's
    /// origin. Earlier releases derive the local point from the screen stamp themselves. Verified on 27 only, as cua gates it.
    static func isWindowLocal(majorVersion: Int) -> Bool { majorVersion >= 27 }
    static let windowLocationIsWindowLocal = isWindowLocal(majorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)

    /// The point to stamp for a screen `point`. Without an origin the screen point is all there is.
    static func windowStamp(_ point: CGPoint, origin: CGPoint?, windowLocal: Bool) -> CGPoint {
        guard windowLocal, let origin else { return point }
        return CGPoint(x: point.x - origin.x, y: point.y - origin.y)
    }

    /// Throws a refusal when the system will not make an event source, which leaves nothing to send.
    init(sink: any PidEventSink, skyLight: SkyLightSymbols, pid: pid_t, window: Int, origin: CGPoint? = nil, windowLocal: Bool = EventPoster.windowLocationIsWindowLocal,
         real: (any RealPointerHost)? = nil) throws {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw ComputerRefusal("background_unavailable", "The system would not create an event source, so nothing was sent.")
        }
        self.sink = sink; self.skyLight = skyLight; self.source = source; self.pid = pid; self.window = window; self.real = real
        self.origin = origin; self.windowLocal = windowLocal
        gesture = Int64(DispatchTime.now().uptimeNanoseconds & 0x3FFF_FFFF)
    }

    /// How the events travelled, for the reply.
    var evidence: [String: JSONValue] { ["event_route": .string(real != nil ? "hid_tap" : publicRoute ? "public_per_pid" : "skylight_per_pid")] }

    var isReal: Bool { real != nil }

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
        let landing = real?.onScreen(step.point) ?? step.point
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: landing, mouseButton: right ? .right : .left) else {
            throw ComputerRefusal("background_unavailable", "A mouse event could not be created, so the gesture was not completed.")
        }
        if let real {
            if checked { try takeover?.check() }
            event.setIntegerValueField(.mouseEventClickState, value: step.clickState)
            event.setIntegerValueField(.eventSourceUserData, value: RickInputTag.value)
            event.flags = flags
            real.post(event)
            takeover?.posted(landing)
            return
        }
        // Phase, click state, button, subtype, the target pid (Chromium's synthetic-event filter), the window routing triple and the gesture id.
        // The off-screen primer keeps its own point: no window origin moves it onto anything.
        let stamped = step.primer ? step.point : Self.windowStamp(step.point, origin: origin, windowLocal: windowLocal)
        skyLight.stamp(event, fields: routing([(0, step.phase), (1, step.clickState), (3, step.button), (7, step.subtype)]), windowLocation: stamped)
        event.flags = flags
        post(event, authenticated: false)
    }

    func wheel(vertical: Int32, horizontal: Int32, at point: CGPoint) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0) else {
            throw ComputerRefusal("background_unavailable", "A scroll event could not be created, so nothing was sent.")
        }
        // The renderer hit-tests the wheel at the event's own location.
        event.location = point
        event.flags = flags
        if let real {
            try takeover?.check()
            event.setIntegerValueField(.eventSourceUserData, value: RickInputTag.value)
            real.post(event)
            return
        }
        skyLight.stamp(event, fields: routing([]), windowLocation: Self.windowStamp(point, origin: origin, windowLocal: windowLocal))
        post(event, authenticated: false)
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
        if let real {
            if checked { try takeover?.check() }
            if Self.modifierCodes.contains(code) { event.type = .flagsChanged }
            event.setIntegerValueField(.eventSourceUserData, value: RickInputTag.value)
            real.post(event)
            return
        }
        // A command chord is a menu key equivalent, which AppKit only fires for events without the authentication envelope; every other key needs it.
        post(event, authenticated: !flags.contains(.maskCommand))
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
