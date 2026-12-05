import RDesign
import SwiftUI

/// What Rick is on an iPhone and where to find it, from the surfaces the app and its extensions really ship.
struct WelcomeStep: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            VStack(alignment: .leading, spacing: RickSpacing.md) {
                RickSectionHeader(title: "Where Rick lives")
                RickFact(symbol: "square.grid.2x2", title: "Widgets and controls",
                         detail: "Add Ask Rick to your Home Screen or Lock Screen, or Talk and New chat to Control Center.")
                RickFact(symbol: "square.and.arrow.up", title: "The Share sheet",
                         detail: "Choose Rick in the Share sheet to send a link, photo, file or text to a chat, or hand it to your Mac.")
                RickFact(symbol: "lock.iphone", title: "Live Activity",
                         detail: "While your Mac works on a task, its progress shows on the Lock Screen and in the Dynamic Island.")
                RickFact(symbol: "waveform", title: "Siri and Shortcuts",
                         detail: "Say \u{201C}Ask Rick\u{201D} or \u{201C}Give Rick a task\u{201D}, or use Rick's actions in Shortcuts.")
            }
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                RickSectionHeader(title: "Your data")
                if let company = app.settings.selectedProvider?.company {
                    Text(verbatim: BrainStep.privacy(company: company))
                } else {
                    Text("Chats, memory, reminders and watches sync through your own iCloud. Rick sends your messages to the model you pick, and only with your OK.")
                }
            }
            .font(.rickCaption)
            .foregroundStyle(Color.rickTextSecondary)
        }
    }
}
