import AppKit
import ApplicationServices
import Foundation
import RHome

/// A running app, reduced to what a demo step needs to name it.
struct DemoApp: Sendable, Equatable {
    let name: String
    let bundleID: String
    let pid: pid_t

    init(name: String, bundleID: String, pid: pid_t) { self.name = name; self.bundleID = bundleID; self.pid = pid }

    init?(_ app: NSRunningApplication?) {
        guard let app else { return nil }
        name = app.localizedName ?? app.bundleIdentifier ?? "an app"
        bundleID = app.bundleIdentifier ?? ""
        pid = app.processIdentifier
    }
}

/// What a click landed on. Every attribute is read with a short messaging timeout, because a hung app must not hold the recording.
struct DemoHit: Sendable {
    enum Landed: Sendable { case nothing, control(role: String, title: String), menu(path: [String]) }
    let app: DemoApp?
    let landed: Landed
}

/// The focused control, for naming a typing run. Keys are kept only when `capturable`: a plain text input positively identified and not a password field.
struct DemoFocus: Sendable {
    let capturable: Bool
    let label: String
}

/// The Accessibility reads the recorder makes, so a test can stand in for another app.
struct DemoReads: Sendable {
    var hit: @Sendable (CGPoint) -> DemoHit
    var focus: @Sendable () -> DemoFocus
    var pageAddress: @Sendable (pid_t) -> String?

    static let system = DemoReads(hit: { DemoAX.hit(at: $0) }, focus: { DemoAX.focus() }, pageAddress: { DemoAX.pageAddress(pid: $0) })
}

/// Reads other apps through Accessibility. All calls are synchronous IPC: run them through `bounded`, never on the main actor.
enum DemoAX {
    private static let timeout: Float = 0.3
    private static let titleAttributes = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
    /// Roles that show content the person reads (subjects, balances, account numbers), so they are named only by a short label with digits masked. A text field's value is what the person typed and is never read.
    private static let contentRoles: Set<String> = ["AXStaticText", "AXLink", "AXCell", "AXRow"]
    private static let textInputs: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    private static let generic: Set<String> = ["AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXUnknown", "AXWindow", "AXImage", "AXStaticText"]
    private static let browsers: Set<String> = ["com.apple.safari", "com.google.chrome", "company.thebrowser.browser", "com.microsoft.edgemac", "com.brave.browser",
                                                "org.mozilla.firefox", "com.operasoftware.opera", "com.vivaldi.vivaldi", "com.apple.safaritechnologypreview"]

    static func isBrowser(_ bundleID: String) -> Bool { browsers.contains(bundleID.lowercased()) }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &out) == .success ? out : nil
    }

    private static func text(_ element: AXUIElement, _ attribute: String) -> String? {
        (value(element, attribute) as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func related(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let found = value(element, attribute), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(found, to: AXUIElement.self)
    }

    private static func name(of element: AXUIElement) -> String? {
        let content = text(element, kAXRoleAttribute).map(contentRoles.contains) == true
        var label = titleAttributes.lazy.compactMap { text(element, $0) }.first
        if label == nil, content { label = text(element, kAXValueAttribute) }
        guard let label else { return nil }
        guard content else { return String(label.prefix(60)) }
        return SecretGuard.looksSecret(label) ? nil : String(label.prefix(40).map { $0.isNumber ? "#" : $0 })
    }

    /// The word for an `AXRole`: "AXPopUpButton" becomes "pop-up button".
    static func words(_ role: String) -> String {
        let names = ["AXPopUpButton": "pop-up button", "AXTextField": "text field", "AXTextArea": "text area", "AXCheckBox": "checkbox", "AXRadioButton": "radio button",
                     "AXMenuItem": "menu item", "AXComboBox": "combo box", "AXStaticText": "text", "AXSecureTextField": "password field", "AXTabGroup": "tab bar", "AXDisclosureTriangle": "disclosure triangle"]
        if let known = names[role] { return known }
        var out = ""
        for character in role.dropFirst(2) { if character.isUppercase, !out.isEmpty { out += " " }; out += character.lowercased() }
        return out.isEmpty ? "control" : out
    }

    static func hit(at point: CGPoint) -> DemoHit {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success, let element = found else { return DemoHit(app: nil, landed: .nothing) }
        AXUIElementSetMessagingTimeout(element, timeout)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let app = DemoApp(NSRunningApplication(processIdentifier: pid))
        let role = text(element, kAXRoleAttribute) ?? ""
        if role == "AXMenuBarItem" { return DemoHit(app: app, landed: .nothing) }
        if role == "AXMenuItem" {
            var path: [String] = [], cursor: AXUIElement? = element
            for _ in 0..<8 {
                guard let current = cursor, text(current, kAXRoleAttribute) != "AXMenuBar" else { break }
                if ["AXMenuItem", "AXMenuBarItem"].contains(text(current, kAXRoleAttribute) ?? ""), let title = text(current, kAXTitleAttribute) { path.insert(title, at: 0) }
                cursor = related(current, kAXParentAttribute)
            }
            return DemoHit(app: app, landed: path.isEmpty ? .nothing : .menu(path: path))
        }
        if text(element, kAXSubroleAttribute) == "AXSecureTextField" { return DemoHit(app: app, landed: .control(role: "password field", title: name(of: element) ?? "")) }
        var cursor: AXUIElement? = element
        for _ in 0..<4 {
            guard let current = cursor else { break }
            let currentRole = text(current, kAXRoleAttribute) ?? ""
            if let title = name(of: current) { return DemoHit(app: app, landed: .control(role: words(generic.contains(currentRole) ? role : currentRole), title: title)) }
            cursor = related(current, kAXParentAttribute)
        }
        return DemoHit(app: app, landed: .control(role: words(role), title: ""))
    }

    static func focus() -> DemoFocus {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        guard let element = related(system, kAXFocusedUIElementAttribute) else { return DemoFocus(capturable: false, label: "") }
        AXUIElementSetMessagingTimeout(element, timeout)
        let plain = text(element, kAXRoleAttribute).map(textInputs.contains) == true && text(element, kAXSubroleAttribute) != "AXSecureTextField"
        return DemoFocus(capturable: plain, label: name(of: element) ?? "")
    }

    /// The address of the front browser window reduced to scheme and host: paths, queries and fragments often hold reset links and tokens. Safari and several others publish `AXDocument`;
    /// otherwise the first web area within a few levels of the window supplies `AXURL`.
    static func pageAddress(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        guard let window = related(app, kAXFocusedWindowAttribute) else { return nil }
        var address = text(window, kAXDocumentAttribute)
        if address == nil {
            var queue = [window], seen = 0
            while !queue.isEmpty, seen < 120, address == nil {
                let current = queue.removeFirst()
                seen += 1
                if text(current, kAXRoleAttribute) == "AXWebArea" {
                    address = (value(current, kAXURLAttribute) as? URL)?.absoluteString
                } else if let children = value(current, kAXChildrenAttribute) as? [AXUIElement] {
                    queue.append(contentsOf: children.prefix(12))
                }
            }
        }
        guard let address, let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty else { return nil }
        return "\(scheme)://\(host)"
    }
}
