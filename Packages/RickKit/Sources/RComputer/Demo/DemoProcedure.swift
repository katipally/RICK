import Foundation
import RHome

/// A demonstration reduced to what can be played back. Controls are named by app, role and title, never by position, so a moved or resized window does not matter.
/// Text typed into a password field or a field Rick could not confirm as plain was never captured, and anything that looks like a secret is dropped here too, so no secret can reach the file.
public struct DemoProcedure: Codable, Sendable, Equatable {
    public enum Step: Codable, Sendable, Equatable {
        case open(app: String)
        case click(app: String, role: String, title: String)
        case menu(app: String, path: [String])
        case type(app: String, field: String, text: String)
        case key(app: String, chord: String)
        /// Something only the person can do: replay stops here and says what.
        case handoff(app: String, what: String)

        public var app: String {
            switch self {
            case .open(let app), .click(let app, _, _), .menu(let app, _), .type(let app, _, _), .key(let app, _), .handoff(let app, _): app
            }
        }
    }

    public static let fileName = "procedure.json"
    public static let maxBytes = 256 * 1024

    public var steps: [Step]

    public init(steps: [Step]) { self.steps = steps }

    /// Page addresses are context and are not played back, since opening one would skip the domain checks every browse goes through. O(steps).
    public init(from demo: [DemoStep]) {
        steps = demo.prefix(DemoRecorder.maxSteps).compactMap { step in
            switch step.kind {
            case .open(let app): .open(app: app)
            case .click(let app, let role, let title):
                title.isEmpty ? .handoff(app: app, what: "click the \(role) the demo clicked, which has no name to find it by") : .click(app: app, role: role, title: title)
            case .menu(let app, let path): .menu(app: app, path: path)
            case .type(let app, let text, let field):
                SecretGuard.looksSecret(text) ? .handoff(app: app, what: "type into the \(field.isEmpty ? "focused" : field) field") : .type(app: app, field: field, text: text)
            case .secret(let app, let field): .handoff(app: app, what: "enter the secret for the \(field.isEmpty ? "next" : field) field")
            case .uncaptured(let app, let field): .handoff(app: app, what: "type the text for the \(field.isEmpty ? "focused" : field) field, which was not captured")
            case .key(let app, let combo): Self.chord(combo).map { .key(app: app, chord: $0) } ?? .handoff(app: app, what: "press \(combo)")
            case .visit: nil
            }
        }
    }

    /// The recorder's "⇧⌘S" as the key tool's "shift+cmd+s". Nil when the tool cannot press it.
    static func chord(_ combo: String) -> String? {
        let modifiers: [Character: String] = ["⌃": "ctrl", "⌥": "alt", "⇧": "shift", "⌘": "cmd"]
        let held = combo.prefix { modifiers[$0] != nil }.compactMap { modifiers[$0] }
        let key = combo.dropFirst(held.count).filter { !$0.isWhitespace }
        let chord = (held + [String(key)]).joined(separator: "+").lowercased()
        return (try? DesktopKey.parse(chord)) == nil ? nil : chord
    }

    /// Nil when the folder has no procedure, or it is too large or unreadable.
    public static func load(from folder: URL) -> DemoProcedure? {
        let file = folder.appendingPathComponent(fileName)
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxBytes, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(DemoProcedure.self, from: data)
    }

    public func write(to folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }

    public static func exists(in folder: URL) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(fileName).path) }
}
