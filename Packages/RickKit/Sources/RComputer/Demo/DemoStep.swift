import Foundation

/// One thing the person did while showing Rick how. Typed text from a password field and anything that looks like a key or code is never kept: only that it happened.
public struct DemoStep: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case open(app: String)
        case click(app: String, role: String, title: String)
        case menu(app: String, path: [String])
        case type(app: String, text: String, field: String)
        case secret(app: String, field: String)
        /// Text was typed where Rick could not confirm a plain text field, so none of it was kept.
        case uncaptured(app: String, field: String)
        case key(app: String, combo: String)
        case visit(app: String, url: String)
    }

    public let id: Int
    public let at: Date
    public let kind: Kind

    public init(id: Int, at: Date = .now, kind: Kind) { self.id = id; self.at = at; self.kind = kind }

    public var app: String {
        switch kind {
        case .open(let app), .click(let app, _, _), .menu(let app, _), .type(let app, _, _), .secret(let app, _), .uncaptured(let app, _), .key(let app, _), .visit(let app, _): app
        }
    }
}
