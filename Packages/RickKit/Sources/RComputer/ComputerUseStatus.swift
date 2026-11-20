import Observation

/// What computer use tells the person: the app Rick works in and that it holds their mouse and keyboard. The overlay writes it; the notch pill reads it.
@MainActor @Observable
public final class ComputerUseStatus {
    public private(set) var app: String?

    public init() {}

    public static var stopTip: String { String(localized: "Press ⌘Esc to stop", bundle: .module, comment: "Tooltip on the notch pill while Rick works in an app") }

    /// What the person is told, and can do, while Rick works in an app. Moving the mouse or typing while Rick holds the real input stops the task until they hand control back.
    public var hint: String? {
        app == nil ? nil : String(localized: "Rick is using your mouse and keyboard. Move the mouse to stop.", bundle: .module, comment: "Notch pill while Rick holds the real mouse and keyboard to work in an app")
    }

    /// `title` with the app it names and the hint after it, or `title` alone while no app is in use.
    public func line(after title: String) -> String {
        guard let app, let hint else { return title }
        return [title.localizedCaseInsensitiveContains(app) ? title : "\(title): \(app)", hint].joined(separator: " · ")
    }

    func start(app: String) { self.app = app }

    func end() { app = nil }
}
