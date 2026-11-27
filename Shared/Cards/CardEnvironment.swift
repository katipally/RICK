import Foundation
import RCore
import SwiftUI

/// Reads an attachment file named `<sha256>.<ext>`. A card never reads a path, so a gallery can only show files the app already owns.
struct CardAttachments: Equatable {
    /// Names the store, so a view is redrawn only when the store changes and not on every update.
    let id: String
    let data: (String) -> Data?

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

extension EnvironmentValues {
    /// Nil where no store is reachable, and for a missing file: an item then draws its symbol.
    @Entry var cardAttachments: CardAttachments?
}

extension WidgetNode.Tone {
    var color: Color { rick.color }

    private var rick: RickTone {
        switch self {
        case .neutral: .neutral
        case .success: .success
        case .warning: .warning
        case .error: .error
        case .accent: .accent
        }
    }
}

extension WidgetNode.Status {
    var tone: WidgetNode.Tone {
        switch self {
        case .pending: .neutral
        case .current: .accent
        case .complete: .success
        case .failed: .error
        }
    }
}
