import RCore
import RHome
import RStore
import SwiftUI

/// Settings > Brain > Usage: this month's spending in dollars against its limit, today's tokens against the day's limit, background learning's share against its daily cap, when the count starts again,
/// and the limits. Only a model billed per token is counted.
struct UsageSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var month = SpendLedger.Month(month: "")
    /// Watch titles by agenda id, for this month's spending per watch.
    @State private var watchTitles: [String: String] = [:]
    @State private var today = TokenLedger.Day(date: "")
    @State private var background = TokenLedger.Day(date: "")
    @State private var resets = Date.now

    private static let turnChoices = [250_000, 500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000]
    private static let dayChoices = [2_000_000, 5_000_000, 10_000_000, 20_000_000, 50_000_000, 100_000_000]
    private static let unattendedChoices = [100_000, 250_000, 500_000, 1_000_000, 2_000_000]
    private static let capChoices: [Double] = [0, 10, 25, 50, 100, 250, 500]

    var body: some View {
        let settings = core.settingsFile.value
        let cap = settings.spendMonthlyCap
        // A model not in the price table is counted in tokens only, so its spending would read as nothing.
        let unpriced = settings.model.map { PriceTable.price(for: $0, overrides: core.home.prices) == nil } ?? false
        let spent = Self.dollars(month.total)
        SettingsSection("Usage") {
            SettingsRow("Spent this month", footnote: "\(Self.spendingNote(background: month.background, unpriced: unpriced))") {
                (cap > 0 ? Text("\(spent) of \(Self.dollars(cap))", comment: "Settings > Usage: dollars spent of the monthly limit, such as $4.20 of $25.00") : Text(spent))
                    .font(.rickCaption).monospacedDigit().foregroundStyle(cap > 0 && month.total >= cap ? Color.rickWarning : Color.rickTextSecondary)
            }
            SettingsRow("Monthly limit", footnote: "Background work, watches and learning stop at 80 percent of it. A chat stops at the limit with Budget reached, and Continue allows one more turn. The count starts again on the first of each month.") {
                SettingsMenu(selection: Binding(get: { cap }, set: { chosen in report.attempt { try core.settingsFile.update { $0.spendMonthlyCap = chosen } } }), options: Self.capChoices) {
                    $0 == 0 ? String(localized: "No limit", comment: "Settings > Usage: no monthly spending limit") : Self.dollars($0)
                }
                .accessibilityLabel(Text("Monthly limit"))
            }
            if !month.byWatch.isEmpty {
                SettingsRow("Watches this month", footnote: "\(Self.watchNote(month.byWatch, titles: watchTitles))") {
                    Text(Self.dollars(month.byWatch.values.reduce(0, +))).font(.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
                }
            }
            SettingsRow("Used today", footnote: "Input and output tokens, cached ones included, as the provider counted them. The count starts again at \(resets.formatted(date: .omitted, time: .shortened)).") {
                Text("\(Self.short(today.used)) of \(Self.short(settings.dailyUsageLimit + today.granted))", comment: "Settings > Usage: tokens used of a limit, such as 1.2M of 20M")
                    .font(.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
                    .accessibilityLabel(Text("\(today.used) tokens used today", comment: "VoiceOver: the exact count of tokens used today"))
            }
            SettingsRow("Background learning today", footnote: "What Rick works out on its own between chats, such as what to remember. It counts toward Used today, and stops for the day at the Background work limit.") {
                Text("\(Self.short(background.used)) of \(Self.short(settings.unattendedUsageLimit))", comment: "Settings > Usage: tokens used of a limit, such as 1.2M of 20M")
                    .font(.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
                    .accessibilityLabel(Text("\(background.used) tokens used by background learning today", comment: "VoiceOver: the exact count of tokens background learning used today"))
            }
            limit("Each turn", footnote: "A chat turn that reaches this stops at a clean point with Budget reached. Continue lets it go on.", choices: Self.turnChoices, value: settings.turnUsageLimit) { $0.turnUsageLimit = $1 }
            limit("Each day", footnote: "Every turn of the day together. Continue allows one more turn past it.", choices: Self.dayChoices, value: settings.dailyUsageLimit) { $0.dailyUsageLimit = $1 }
            limit("Background work", footnote: "One watch run, background task or message from your phone, with every turn of a long job counted together. It stops, says why in Activity, and never continues by itself. The same number also caps background learning for the whole day.", choices: Self.unattendedChoices, value: settings.unattendedUsageLimit) { $0.unattendedUsageLimit = $1 }
            Text("Apple’s models cost nothing per token, so they are not counted.").settingsFootnote()
        }
        .task {
            await ChangeFeed.follow([.rickUsageChanged, .rickSpendChanged, .NSCalendarDayChanged, .NSSystemTimeZoneDidChange, .NSSystemClockDidChange]) {
                month = core.spend.month()
                if !month.byWatch.isEmpty, let watches = try? await core.agendaStore.list([.watch], includeEnded: true) {
                    watchTitles = Dictionary(watches.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
                }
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

    private static func dollars(_ amount: Double) -> String { amount.formatted(.currency(code: "USD")) }

    /// The watches that cost the most this month, one per line with its dollars, then how many more. A watch deleted since has no title left. O(W log W).
    private static func watchNote(_ spent: [String: Double], titles: [String: String]) -> String {
        let ranked = spent.sorted { $0.value > $1.value }, shown = 5
        let lines = ranked.prefix(shown).map { "\(titles[$0.key] ?? String(localized: "A deleted watch")): \(dollars($0.value))" }
        return (lines + (ranked.count > shown ? [String(localized: "and \(ranked.count - shown) more")] : [])).joined(separator: "\n")
    }

    private static func spendingNote(background: Double, unpriced: Bool) -> String {
        let share = String(localized: "Background work and watches spent \(dollars(background)) of it. Prices are the providers' own, checked \(PriceTable.checked); a prices.json in ~/.rick replaces them.")
        return unpriced ? share + " " + String(localized: "The selected model's price is unknown, so its use counts in tokens only.") : share
    }
}
