import Foundation

/// The `LinkControl` kinds of remote control. The phone sends pointer, key and request; the Mac sends state.
public enum InputKind {
    public static let pointer = "input.pointer"
    public static let key = "input.key"
    public static let controlRequest = "control.request"
    public static let controlState = "control.state"
}

public enum KeyModifier: String, Codable, Sendable { case command, option, control, shift }

public enum PointerAction: String, Codable, Sendable { case move, down, up, click, doubleClick, rightClick, scroll }

public struct PointerInput: Codable, Equatable, Sendable {
    public var action: PointerAction
    /// 0...1 across the streamed content, from its top left.
    public var x: Double
    public var y: Double
    /// Scroll distance in points; zero for every other action.
    public var dx: Double
    public var dy: Double
    public var modifiers: [KeyModifier]

    public init(action: PointerAction, x: Double, y: Double, dx: Double = 0, dy: Double = 0, modifiers: [KeyModifier] = []) {
        (self.action, self.x, self.y, self.dx, self.dy, self.modifiers) = (action, x, y, dx, dy, modifiers)
    }
}

public enum SpecialKey: String, Codable, Sendable { case returnKey, escape, tab, delete, forwardDelete, left, right, up, down, home, end, pageUp, pageDown, space }

/// Exactly one of `text` and `key` is set.
public struct KeyInput: Codable, Equatable, Sendable {
    public var text: String?
    public var key: SpecialKey?
    public var modifiers: [KeyModifier]

    public init(text: String? = nil, key: SpecialKey? = nil, modifiers: [KeyModifier] = []) { (self.text, self.key, self.modifiers) = (text, key, modifiers) }
}

/// Phone to Mac. `take` true takes the Mac over; false gives it back.
public struct ControlRequest: Codable, Equatable, Sendable {
    public var take: Bool

    public init(take: Bool) { self.take = take }
}

public enum ControlDriver: String, Codable, Sendable { case idle, agent, phone, local }

/// Mac to phone: who is driving, and why when it just changed hands.
public struct ControlState: Codable, Equatable, Sendable {
    public var driver: ControlDriver
    public var reason: String?

    public init(driver: ControlDriver, reason: String? = nil) { (self.driver, self.reason) = (driver, reason) }
}
