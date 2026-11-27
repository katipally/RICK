import RHome
import SwiftUI

/// Settings > Brain > Usage: today's tokens against the day's limit, background learning's share against its daily cap, when the count starts again, and the three limits. Only a model billed per token is counted.
struct UsageSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var today = TokenLedger.Day(date: "")
    @State private var background = TokenLedger.Day(date: "")
    @State private var resets = Date.now

    private static let turnChoices = [250_000, 500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000]
    private static let dayChoices = [2_000_000, 5_000_000, 10_000_000, 20_000_000, 50_000_000, 100_000_000]
    private static let unattendedChoices = [100_000, 250_000, 500_000, 1_000_000, 2_000_000]

    var body: some View {
        let settings = core.settingsFile.value
        SettingsSection("Usage") {
            SettingsRow("Used today", footnote: "Input and output tokens, cached ones included, as the provider counted them. The count starts again at \(resets.formatted(date: .omitted, time: .shortened)).") {
                Text("\(Self.short(today.used)) of \(Self.short(settings.dailyUsageLimit + today.granted))", comment: "Settings > Usage: tokens used today of the day's limit, such as 1.2M of 20M")
                    .font(.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
                    .accessibilityLabel(Text("\(today.used) tokens used today", comment: "VoiceOver: the exact count of tokens used today"))
            }
            SettingsRow("Background learning today", footnote: "What Rick works out on its own between chats, such as what to remember. It counts toward Used today, and stops for the day at the Routines and background work limit.") {
                Text("\(Self.short(background.used)) of \(Self.short(settings.unattendedUsageLimit))", comment: "Settings > Usage: tokens background learning used today of its daily cap, such as 120K of 500K")
                    .font(.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
                    .accessibilityLabel(Text("\(background.used) tokens used by background learning today", comment: "VoiceOver: the exact count of tokens background learning used today"))
            }
            limit("Each turn", footnote: "A chat turn that reaches this stops at a clean point with Budget reached. Continue lets it go on.", choices: Self.turnChoices, value: settings.turnUsageLimit) { $0.turnUsageLimit = $1 }
            limit("Each day", footnote: "Every turn of the day together. Continue allows one more turn past it.", choices: Self.dayChoices, value: settings.dailyUsageLimit) { $0.dailyUsageLimit = $1 }
            limit("Routines and background work", footnote: "One routine, background task or message from your phone, with every turn of a long job counted together. It stops, says why in Activity, and never continues by itself. The same number also caps background learning for the whole day.", choices: Self.unattendedChoices, value: settings.unattendedUsageLimit) { $0.unattendedUsageLimit = $1 }
            Text("Apple’s models cost nothing per token, so they are not counted.").settingsFootnote()
        }
        .task {
            await ChangeFeed.follow([.rickUsageChanged, .NSCalendarDayChanged, .NSSystemTimeZoneDidChange, .NSSystemClockDidChange]) {
                today = core.usage.today()
                background = core.backgroundUsage.today()
                resets = core.usage.resets()
            }
        }
    }

    private func limit(_ title: LocalizedStringKey, footnote: LocalizedStringKey, choices: [Int], value: Int, set: @escaping (inout RickSettings, Int) -> Void) -> some View {
        SettingsRow(title, footnote: footnote) {
            SettingsMenu(selection: Binding(get: { value }, set: { chosen in report.attempt { try core.settingsFile.update { set(&$0, chosen) } } }), options: choices) { Self.short($0) }
                .accessibilityLabel(Text(title))
        }
    }

    /// A token count as 250K or 1.2M, in the person's locale.
    private static func short(_ tokens: Int) -> String { tokens.formatted(.number.notation(.compactName)) }
}
