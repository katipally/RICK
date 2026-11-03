import Foundation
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
