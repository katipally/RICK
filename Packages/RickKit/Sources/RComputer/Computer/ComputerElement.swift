import ApplicationServices
import Foundation

enum ElementOutcome: Sendable, Equatable {
    case done
    /// The element does not have that action or attribute.
    case unsupported
    /// The app did not answer, or Accessibility is off.
    case unreachable
    case failed(Int32)
}

/// The accessibility surface for reading a tree and writing one value. The system implements it with AXUIElement; tests implement it with a fake tree.
/// It sits beside `UIElementRef`, which the walkers use, because this one also writes values.
protocol ComputerElement: Sendable {
    func node() -> UINode
    func elements(_ attribute: String) -> [any ComputerElement]
    func element(_ attribute: String) -> (any ComputerElement)?
    func text(_ attribute: String) -> String?
    func isSettable(_ attribute: String) -> Bool
    func write(_ attribute: String, text: String) -> ElementOutcome
    func write(_ attribute: String, flag: Bool) -> ElementOutcome
}

extension ComputerElement {
    func children() -> [any ComputerElement] { elements(kAXChildrenAttribute) }
}

/// The machine's accessibility service.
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

    func elements(_ attribute: String) -> [any ComputerElement] {
        var result: CFArray?
        guard AXUIElementCopyAttributeValues(element, attribute as CFString, 0, Self.childLimit, &result) == .success,
              let list = result as? [AXUIElement] else { return [] }
        return list.map(adopt)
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

    func write(_ attribute: String, text: String) -> ElementOutcome {
        Self.outcome(AXUIElementSetAttributeValue(element, attribute as CFString, text as CFString))
    }

    func write(_ attribute: String, flag: Bool) -> ElementOutcome {
        Self.outcome(AXUIElementSetAttributeValue(element, attribute as CFString, NSNumber(value: flag)))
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
