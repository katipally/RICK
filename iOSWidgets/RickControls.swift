import AppIntents
import SwiftUI
import WidgetKit

/// Starts voice from Control Center, the Lock Screen or the Action Button, without opening the app. A button and not a toggle: the conversation can end on its own (quiet too long, a call, the app being killed) with no way to tell the control, so a toggle could show a state that is gone.
struct TalkControl: ControlWidget {
    static let kind = "com.katipally.rick.control.talk"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: StartVoiceIntent()) {
                Label("Talk to Rick", systemImage: "waveform")
            }
        }
        .displayName("Talk to Rick")
        .description("Starts a voice conversation that keeps listening with the screen off.")
    }
}

struct NewChatControl: ControlWidget {
    static let kind = "com.katipally.rick.control.newChat"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenRickIntent(.newChat)) {
                Label("New chat", systemImage: "square.and.pencil")
            }
        }
        .displayName("New chat")
        .description("Opens Rick on a new chat, ready to type in.")
    }
}
