import ApplicationServices
import Foundation

/// What an actionable control reports beyond its role and label.
struct ControlState: Sendable, Equatable {
    /// AXValue of any type, as text: a slider reads "8" and a checkbox "1".
    var value = ""
    var valueDescription = ""
    var minValue: Double?
    var maxValue: Double?
    var selected: Bool?
}

enum ElementOutcome: Sendable, Equatable {
    case done
    /// The element does not have that action or attribute.
    case unsupported
    /// The app did not answer, or Accessibility is off.
    case unreachable
    case failed(Int32)
}

/// The accessibility surface the computer driver needs. The system implements it with AXUIElement; tests implement it with a fake tree.
/// It sits beside `UIElementRef`, which the older readers use, because the driver also reads actions and writes values.
protocol ComputerElement: Sendable {
    func node() -> UINode
    func actions() -> [String]
    func help() -> String
    func controlState() -> ControlState
    func elements(_ attribute: String) -> [any ComputerElement]
    func element(_ attribute: String) -> (any ComputerElement)?
    func text(_ attribute: String) -> String?
    func isSettable(_ attribute: String) -> Bool
    func perform(_ action: String) -> ElementOutcome
    func write(_ attribute: String, text: String) -> ElementOutcome
    func write(_ attribute: String, number: Double) -> ElementOutcome
    func write(_ attribute: String, flag: Bool) -> ElementOutcome
    /// A position (`AXPosition`) or a size (`AXSize`), in screen points.
    func write(_ attribute: String, point: CGPoint) -> ElementOutcome
    func write(_ attribute: String, size: CGSize) -> ElementOutcome
    /// `AXSelectedTextRange`, for an element that holds text.
    func textSelection() -> NSRange?
    func select(_ range: NSRange) -> ElementOutcome
    /// The fonts of a range of text, in order, from `AXAttributedStringForRange`.
    func fontRuns(in range: NSRange) -> [FontRun]?
    /// The innermost element at a screen point, asked of an application element. Nil when nothing is there or the app cannot say.
    func hit(at point: CGPoint) -> (any ComputerElement)?
    /// CGWindowID of an AXWindow, when the system can say.
    var windowID: Int? { get }
    func isSame(as other: any ComputerElement) -> Bool
}

extension ComputerElement {
    func children() -> [any ComputerElement] { elements(kAXChildrenAttribute) }
    func hit(at point: CGPoint) -> (any ComputerElement)? { nil }
    func write(_ attribute: String, point: CGPoint) -> ElementOutcome { .unsupported }
    func write(_ attribute: String, size: CGSize) -> ElementOutcome { .unsupported }
    func textSelection() -> NSRange? { nil }
    func select(_ range: NSRange) -> ElementOutcome { .unsupported }
    func fontRuns(in range: NSRange) -> [FontRun]? { nil }
}

/// Everything the driver needs from the machine's accessibility service.
protocol ComputerAX: Sendable {
    var isTrusted: Bool { get }
    func application(pid: pid_t) -> any ComputerElement
}

/// AXUIElement is thread-safe to call and reference-counted; it only lacks a Sendable annotation.
struct AXComputerElement: ComputerElement, @unchecked Sendable {
    /// Seconds one call may wait on a stuck app. The timeout is per element object, so each child inherits it.
    static let messagingTimeout: Float = 2
    /// Most children one read returns, so a table of thousands of rows cannot stall a walk.
    static let childLimit = 200

    let element: AXUIElement
    var timeout: Float = Self.messagingTimeout

    func node() -> UINode {
        var node = AXElement(element: element, timeout: timeout).node()
        if node.role.isEmpty { node.role = "AXUnknown" }
        return node
    }

    func actions() -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    func help() -> String { text(kAXHelpAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

    func controlState() -> ControlState {
        var state = ControlState(value: text(kAXValueAttribute) ?? "", valueDescription: text(kAXValueDescriptionAttribute) ?? "")
        state.minValue = text(kAXMinValueAttribute).flatMap(Double.init)
        state.maxValue = text(kAXMaxValueAttribute).flatMap(Double.init)
        state.selected = text(kAXSelectedAttribute).map { $0 == "1" }
        return state
    }

    func elements(_ attribute: String) -> [any ComputerElement] {
        var result: CFArray?
        guard AXUIElementCopyAttributeValues(element, attribute as CFString, 0, Self.childLimit, &result) == .success,
              let list = result as? [AXUIElement] else { return [] }
        return list.map(adopt)
    }

    func hit(at point: CGPoint) -> (any ComputerElement)? {
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(element, Float(point.x), Float(point.y), &found) == .success, let found else { return nil }
        return adopt(found)
    }

    func element(_ attribute: String) -> (any ComputerElement)? {
        guard let value = copy(attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return adopt(unsafeDowncast(value, to: AXUIElement.self))
    }

    /// Strings and numbers as text; a boolean reads "1" or "0". Anything else, such as a point, is nil.
    func text(_ attribute: String) -> String? {
        guard let value = copy(attribute) else { return nil }
        if let string = value as? String { return string }
        return (value as? NSNumber)?.stringValue
    }

    func isSettable(_ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success && settable.boolValue
    }

    func perform(_ action: String) -> ElementOutcome { Self.outcome(AXUIElementPerformAction(element, action as CFString)) }

    func write(_ attribute: String, text: String) -> ElementOutcome {
        Self.outcome(AXUIElementSetAttributeValue(element, attribute as CFString, text as CFString))
    }

    func write(_ attribute: String, number: Double) -> ElementOutcome {
        Self.outcome(AXUIElementSetAttributeValue(element, attribute as CFString, NSNumber(value: number)))
    }

    func write(_ attribute: String, flag: Bool) -> ElementOutcome {
        Self.outcome(AXUIElementSetAttributeValue(element, attribute as CFString, NSNumber(value: flag)))
    }

    func write(_ attribute: String, point: CGPoint) -> ElementOutcome {
        var value = point
        return AXValueCreate(.cgPoint, &value).map { Self.outcome(AXUIElementSetAttributeValue(element, attribute as CFString, $0)) } ?? .failed(AXError.illegalArgument.rawValue)
    }

    func write(_ attribute: String, size: CGSize) -> ElementOutcome {
        var value = size
        return AXValueCreate(.cgSize, &value).map { Self.outcome(AXUIElementSetAttributeValue(element, attribute as CFString, $0)) } ?? .failed(AXError.illegalArgument.rawValue)
    }

    func textSelection() -> NSRange? {
        guard let value = copy(kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &range) ? NSRange(location: range.location, length: range.length) : nil
    }

    func select(_ range: NSRange) -> ElementOutcome {
        var span = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &span) else { return .failed(AXError.illegalArgument.rawValue) }
        return Self.outcome(AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value))
    }

    /// One run per change of font; at most `TextStyle.runLimit` are read. O(runs) calls into the app's text.
    func fontRuns(in range: NSRange) -> [FontRun]? {
        var span = CFRange(location: range.location, length: range.length)
        guard span.length > 0, let parameter = AXValueCreate(.cfRange, &span) else { return nil }
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, "AXAttributedStringForRange" as CFString, parameter, &result) == .success,
              let result, CFGetTypeID(result) == CFAttributedStringGetTypeID() else { return nil }
        let text = unsafeDowncast(result, to: CFAttributedString.self)
        let length = CFAttributedStringGetLength(text)
        var runs: [FontRun] = []
        var at = 0
        while at < length, runs.count < TextStyle.runLimit {
            var effective = CFRange()
            let attributes = CFAttributedStringGetAttributesAndLongestEffectiveRange(text, at, CFRange(location: 0, length: length), &effective) as? [String: Any]
            let font = attributes?["AXFont"] as? [String: Any]
            let name = (font?["AXFontName"] as? String) ?? (font?["AXVisibleName"] as? String) ?? ""
            runs.append(FontRun(font: name.isEmpty ? "unknown font" : name, size: (font?["AXFontSize"] as? NSNumber)?.doubleValue ?? 0, length: effective.length))
            at = effective.location + max(effective.length, 1)
        }
        return runs
    }

    /// `_AXUIElementGetWindow` is the only way to tie an AXWindow to its CGWindowID. Nil when the symbol is gone, which callers treat as unknown.
    var windowID: Int? {
        guard let resolve = axGetWindow else { return nil }
        var id: CGWindowID = 0
        return resolve(element, &id) == .success && id != 0 ? Int(id) : nil
    }

    func isSame(as other: any ComputerElement) -> Bool {
        guard let other = other as? AXComputerElement else { return false }
        return CFEqual(element, other.element)
    }

    private func copy(_ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }

    private func adopt(_ child: AXUIElement) -> AXComputerElement {
        AXUIElementSetMessagingTimeout(child, timeout)
        return AXComputerElement(element: child, timeout: timeout)
    }

    private static func outcome(_ error: AXError) -> ElementOutcome {
        switch error {
        case .success: .done
        case .actionUnsupported, .attributeUnsupported, .noValue: .unsupported
        case .cannotComplete, .apiDisabled, .notImplemented: .unreachable
        default: .failed(error.rawValue)
        }
    }
}

private typealias AXGetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

private let axGetWindow: AXGetWindow? = {
    guard let handle = dlopen(nil, RTLD_NOW), let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
    return unsafeBitCast(symbol, to: AXGetWindow.self)
}()

struct SystemComputerAX: ComputerAX {
    private let backend = SystemComputerBackend()

    var isTrusted: Bool { AXIsProcessTrusted() }

    /// The root comes from `SystemComputerBackend`, which asks Chromium and Electron apps to build their accessibility tree.
    func application(pid: pid_t) -> any ComputerElement {
        let root = (backend.root(pid: pid) as? AXElement)?.element ?? AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, AXComputerElement.messagingTimeout)
        return AXComputerElement(element: root)
    }
}
