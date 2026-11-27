import Observation

/// What computer use tells the person: the app Rick works in and how to stop it. The turn's gate writes it; the notch pill reads it.
@MainActor @Observable
public final class ComputerUseStatus {
    public private(set) var app: String?
    /// Whether the person's own keyboard and mouse pause Rick (`Takeover`), which needs Input Monitoring.
    public private(set) var pausable = true

    public init() {}

    public static var stopTip: String { String(localized: "Press ⌘Esc to stop", bundle: .module, comment: "Tooltip on the notch pill while Rick works in an app") }
    public static var unpausableTip: String {
        String(localized: "Press ⌘Esc to stop. Rick can't pause when you take over, because Input Monitoring is off", bundle: .module, comment: "Tooltip on the notch pill while Rick works in an app and cannot see the person's keyboard and mouse")
    }

    /// What the person is told, and can do, while Rick works in an app.
    public var hint: String? { app == nil ? nil : pausable ? Self.stopTip : Self.unpausableTip }

    /// `title` with the app it names and the hint after it, or `title` alone while no app is in use.
    public func line(after title: String) -> String {
        guard let app, let hint else { return title }
        return [title.localizedCaseInsensitiveContains(app) ? title : "\(title): \(app)", hint].joined(separator: " · ")
    }

    func start(app: String, pausable: Bool) {
        self.app = app
        if self.pausable != pausable { self.pausable = pausable }
    }

    func end() { app = nil }
}
