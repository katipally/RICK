import AppKit
import ApplicationServices
import RComputer

/// The focused text field of an app, read before Rick writes into it. The text lands there or nowhere.
struct FocusedField: @unchecked Sendable {
    var pid: pid_t
    var bundleID: String
    var appName: String
    var windowTitle: String?
    var isSecure: Bool
    var element: AXUIElement?
    var role: String?
    var window: AXUIElement?

    /// How long one Accessibility call may wait on an app that has stopped answering.
    static let messagingTimeout: Float = 0.2
    /// A browser builds its accessibility tree a moment after being asked, so `current` looks again this many times, `treePoll` apart. Not measured; it bounds the wait on a field that is not there.
    private static let treePolls = 5
    private static let treePoll = Duration.milliseconds(40)
    private static let nativeTextRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
    /// Native fields sit a few levels under their window; a page nests deeper, so a chain this long without reaching the window is taken as one.
    private static let maxAncestors = 64

    func read() -> String? {
        var value: CFTypeRef?
        guard let element else { return nil }
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// True for a plain Cocoa text control, which takes its text straight through Accessibility. A web page or an Electron field has a web area above it whatever the app is, and gets a paste.
    var insertsNatively: Bool {
        guard let element, let role, Self.nativeTextRoles.contains(role) else { return false }
        var node = element
        for _ in 0..<Self.maxAncestors {
            AXUIElementSetMessagingTimeout(node, Self.messagingTimeout)
            guard let parent = Self.elementAttribute(node, kAXParentAttribute) else { return true }
            AXUIElementSetMessagingTimeout(parent, Self.messagingTimeout)
            switch Self.textAttribute(parent, kAXRoleAttribute) {
            case "AXWebArea": return false
            case kAXWindowRole: return true
            default: node = parent
            }
        }
        return false
    }

    private static func textAttribute(_ owner: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(owner, attribute as CFString, &value) == .success ? value as? String : nil
    }

    private static func elementAttribute(_ owner: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(owner, attribute as CFString, &value) == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// `read` off the main actor: each Accessibility call to an app that has stopped answering waits up to `messagingTimeout`.
    @concurrent func value() async -> String? { read() }

    /// The focused field of the app in front, or of the app `pid` names. A browser shows none until its accessibility tree is switched on, so that is asked for once.
    /// Off the main actor: it makes up to a dozen Accessibility calls, and each waits up to `messagingTimeout` on an app that has stopped answering.
    @concurrent static func current(pid: pid_t? = nil) async -> FocusedField? {
        guard let app = pid.flatMap(NSRunningApplication.init(processIdentifier:)) ?? NSWorkspace.shared.frontmostApplication else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, messagingTimeout)
        var element = elementAttribute(root, kAXFocusedUIElementAttribute)
        // Only an app that accepts the request has a tree to wait for.
        if element == nil, AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
            for _ in 0..<treePolls where element == nil {
                try? await Task.sleep(for: treePoll)
                element = elementAttribute(root, kAXFocusedUIElementAttribute)
            }
        }
        guard let element else { return nil }
        let window = elementAttribute(root, kAXFocusedWindowAttribute)
        let secure = textAttribute(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole || textAttribute(element, kAXRoleDescriptionAttribute)?.localizedCaseInsensitiveContains("secure") == true
        return FocusedField(pid: app.processIdentifier, bundleID: app.bundleIdentifier ?? "", appName: app.localizedName ?? "", windowTitle: window.flatMap { textAttribute($0, kAXTitleAttribute) },
                            isSecure: secure, element: element, role: textAttribute(element, kAXRoleAttribute), window: window)
    }
}

/// How one way of inserting went.
enum InsertOutcome: Equatable, Sendable {
    /// The app was handed all of the text without an error. Whether it went in is for a read of the field to say, where the field can be read.
    case handed
    /// The app answered with an error that does not say whether it applied the text, as a slow one does. The text may be in.
    case unsure
    /// Part of the text went in and the rest did not, so no other way may add it again.
    case partial(landed: Int, total: Int, reason: String?)
    /// Nothing went in.
    case failed
}

/// One way of getting text into a field.
@MainActor protocol TextInserter {
    func insert(_ text: String, into field: FocusedField) async -> InsertOutcome
}

struct AccessibilityInserter: TextInserter {
    @concurrent func insert(_ text: String, into field: FocusedField) async -> InsertOutcome {
        guard let element = field.element else { return .failed }
        AXUIElementSetMessagingTimeout(element, FocusedField.messagingTimeout)
        switch AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) {
        case .success: return .handed
        case .cannotComplete, .failure: return .unsure
        default: return .failed
        }
    }
}

struct PasteInserter: TextInserter {
    func insert(_ text: String, into field: FocusedField) async -> InsertOutcome {
        (try? await FieldInput.paste(text, into: field.pid)) == true ? .handed : .failed
    }
}

struct TypingInserter: TextInserter {
    func insert(_ text: String, into field: FocusedField) async -> InsertOutcome {
        guard let run = try? await FieldInput.type(text, into: field.pid) else { return .failed }
        return run.isWhole ? .handed : run.landed == 0 ? .failed : .partial(landed: run.landed, total: run.total, reason: run.stopped)
    }
}

/// How a text ended up in the field.
enum Insertion: Equatable {
    /// In, and `after` is what the field then held, or nil where the field cannot be read back.
    case inserted(after: String?)
    case partial(landed: Int, total: Int, reason: String?)
    case failed
}

/// The shared way text gets into another app's field: try each way in order, read the field back, stop once the text is in.
@MainActor
enum FieldInsertion {
    /// How long a read of the field, or of whether it takes Accessibility text, may hold up the words. Past it the field is treated as one that needs a paste.
    static let lookupTimeout = Duration.milliseconds(150)
    /// Some apps apply an insertion a moment later, so a field is read back this many times, `readBackGap` apart, before the text is taken as not there. Not measured.
    static let readBackPolls = 12
    static let readBackGap = Duration.milliseconds(50)

    /// The ways to insert, in the order tried. A plain Cocoa field takes Accessibility text; everything else gets a paste. Typing is for when a paste could not be posted at all.
    static func ladder(native: Bool) -> [any TextInserter] {
        native ? [AccessibilityInserter(), PasteInserter(), TypingInserter()] : [PasteInserter(), TypingInserter()]
    }

    /// The field changed by the text, or by something close to it when the app rewrites what it is given (autocorrect, smart quotes).
    static func landed(_ text: String, before: String?, after: String) -> Bool {
        guard after != before else { return false }
        return after.contains(text) || after.count > (before?.count ?? 0)
    }

    /// Tries each inserter in order until the text is in, and runs no later one after that, so it is never put in twice. With `verify`, a field that can be read back decides: an app that
    /// answered with an error, or with success, but whose field does not show the text is tried with the next way; one that answered with an error and whose field shows the text is done.
    /// Without it, or when the field stops answering a read, the ladder stops, since a field that cannot be read back may still hold the text; only one read back as unchanged moves on.
    static func insert(_ text: String, into field: FocusedField, before: String?, verify: Bool, using inserters: [any TextInserter],
                       readBack: (() async -> String?)? = nil, polls: Int = readBackPolls, gap: Duration = readBackGap) async -> Insertion {
        let read = readBack ?? { await field.value() }
        for inserter in inserters {
            let outcome = await inserter.insert(text, into: field)
            switch outcome {
            case .failed: continue
            case .partial(let landed, let total, let reason): return .partial(landed: landed, total: total, reason: reason)
            case .handed, .unsure:
                guard verify else { return .inserted(after: nil) }
                var readable = true
                if let after = await shown(text, before: before, polls: polls, gap: gap, read: { let value = await read(); readable = readable && value != nil; return value }) { return .inserted(after: after) }
                guard readable else { return .inserted(after: nil) }
            }
        }
        return .failed
    }

    /// What the field holds once it shows `text`, read back for up to `polls` x `gap`; nil when it never does.
    static func shown(_ text: String, before: String?, polls: Int, gap: Duration, read: () async -> String?) async -> String? {
        for _ in 0..<polls {
            try? await Task.sleep(for: gap)
            guard let after = await read() else { return nil }
            if landed(text, before: before, after: after) { return after }
        }
        return nil
    }
}
