import RComputer
import SwiftUI

/// What the newest chat turn handed the model from the screen, for the eye in the pill: the front app and each kind of screen text, plus a picture when one went too.
struct SharedContext: Equatable {
    let shared: FrontSnapshot.Shared
    let picture: Bool

    var label: String {
        var kinds: [String] = []
        if shared.window { kinds.append(String(localized: "window title")) }
        if shared.page { kinds.append(String(localized: "page address")) }
        if shared.selection { kinds.append(String(localized: "selected text")) }
        if shared.dialogs { kinds.append(String(localized: "dialogs on screen")) }
        if picture { kinds.append(String(localized: "a picture of the window")) }
        let list = kinds.formatted(.list(type: .and))
        if shared.app.isEmpty { return kinds.isEmpty ? String(localized: "Shared with your model: that no app is in front.") : String(localized: "Shared with your model: \(list).") }
        return kinds.isEmpty ? String(localized: "Shared with your model: the name of \(shared.app).") : String(localized: "Shared with your model from \(shared.app): \(list).")
    }
}

/// The eye beside the pill's status while a turn carries what you are looking at. Its words ride the row's own label and tooltip, so the glyph itself is hidden from VoiceOver.
struct SharedContextMark: View {
    var body: some View {
        Image(systemName: "eye").font(.rickStatus).foregroundStyle(Color.rickTextSecondary).accessibilityHidden(true)
    }
}
