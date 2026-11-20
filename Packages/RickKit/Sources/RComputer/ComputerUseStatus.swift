import Observation

/// What computer use tells the person: the app Rick works in and how to stop it. The turn's gate writes it; the notch pill reads it.
@MainActor @Observable
public final class ComputerUseStatus {
    public private(set) var app: String?

    public init() {}

    public static var stopTip: String { String(localized: "Press ⌘Esc to stop", bundle: .module, comment: "Tooltip on the notch pill while Rick works in an app") }

    /// What the person is told, and can do, while Rick works in an app.
    public var hint: String? { app == nil ? nil : Self.stopTip }

    /// `title` with the app it names and the hint after it, or `title` alone while no app is in use.
    public func line(after title: String) -> String {
        guard let app, let hint else { return title }
        return [title.localizedCaseInsensitiveContains(app) ? title : "\(title): \(app)", hint].joined(separator: " · ")
    }

    func start(app: String) { self.app = app }

    func end() { app = nil }
}
