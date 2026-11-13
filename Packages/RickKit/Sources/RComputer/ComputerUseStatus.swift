import Observation

/// What computer use tells the person: the app Rick works in and whether it uses their mouse and keyboard. The overlay writes it; the notch pill reads it.
@MainActor @Observable
public final class ComputerUseStatus {
    public private(set) var app: String?
    public private(set) var realInput = false
    private var keyboard = false
    /// Set while a real action waits for the person's hands to be still.
    public private(set) var waitingForIdle = false

    public init() {}

    public static var stopTip: String { String(localized: "Press ⌘Esc to stop", bundle: .module, comment: "Tooltip on the notch pill while Rick works in an app") }

    /// What the person can do right now. A key press is only seen with Input Monitoring; the mouse is caught either way, by where the pointer is.
    /// Moving the mouse or typing while Rick holds the real input pauses the task until they resume.
    public var hint: String? {
        guard app != nil else { return nil }
        if waitingForIdle { return String(localized: "Waiting for you to pause", bundle: .module, comment: "Notch pill while Rick holds a real mouse and keyboard action until the person stops typing or moving the mouse") }
        guard realInput else { return String(localized: "Background first, your cursor only if needed", bundle: .module, comment: "Notch pill while Rick works in an app in the background") }
        return keyboard ? String(localized: "Move the mouse or press a key to pause", bundle: .module, comment: "Notch pill while Rick uses the real mouse and keyboard, with Input Monitoring allowed")
                        : String(localized: "Move the mouse to pause", bundle: .module, comment: "Notch pill while Rick uses the real mouse and keyboard")
    }

    /// `title` with the app it names and the hint after it, or `title` alone while no app is in use.
    public func line(after title: String) -> String {
        guard let app, let hint else { return title }
        return [title.localizedCaseInsensitiveContains(app) ? title : "\(title): \(app)", hint].joined(separator: " · ")
    }

    func start(app: String) { self.app = app }

    func input(real: Bool, keyboard: Bool) { realInput = real; self.keyboard = keyboard }

    func waiting(_ on: Bool) { waitingForIdle = on }

    func end() { app = nil; realInput = false; waitingForIdle = false }
}
