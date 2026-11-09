import RHome
import SwiftUI

/// Proactive Rick in Settings: the master switch, how often Rick speaks up, which sources may, the briefs and quiet hours.
struct ProactiveSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    private var settings: ProactiveSettings { core.settingsFile.value.proactive }

    private func binding<Value>(_ key: WritableKeyPath<ProactiveSettings, Value>) -> Binding<Value> {
        Binding(get: { settings[keyPath: key] }, set: { value in report.attempt { try core.setProactive { $0[keyPath: key] = value } } })
    }

    var body: some View {
        SettingsToggle("Let Rick speak up",
                       footnote: "Rick may offer a suggestion or a brief without being asked, in a pill under the notch. Urgent items, such as a reminder you set coming due, always get through, except while you are in a meeting. Turn this off and Rick says nothing on its own.",
                       isOn: binding(\.enabled))
        if settings.enabled {
            volume
            sources
            briefs
            quiet
            SettingsToggle("Stay quiet during a Focus",
                           footnote: "Holds suggestions while a macOS Focus is on, once you allow Rick to see that in the prompt macOS shows. Rick also stays quiet during meetings, in fullscreen apps, while the notch is open and while you type to Rick.",
                           isOn: Binding(get: { settings.respectFocus }, set: { value in
                               report.attempt { try core.setProactive { $0.respectFocus = value } }
                               if value { ProactiveLive.requestFocusAccess() }
                           }))
            blocked
            SettingsRow("Try it", footnote: "Shows a test suggestion. Close the notch to see it float below it.") {
                Button("Show a test suggestion") { core.proactive.submit(Self.test) }
            }
            SettingsDisclosure("Recent activity") { history }
        }
    }

    private var volume: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text("How often").font(.rickBody).foregroundStyle(Color.rickTextPrimary)
            RickSegmented(label: "How often Rick speaks up", options: ProactiveVolume.allCases, selection: binding(\.volume), title: Self.name)
            Text(Self.footnote(settings.volume)).settingsFootnote()
        }
    }

    @ViewBuilder private var sources: some View {
        Text("What Rick may suggest").font(.rickRow).foregroundStyle(Color.rickTextSecondary)
        SettingsToggle("Reminders", footnote: "A reminder you set coming due.", isOn: binding(\.reminders))
        SettingsToggle("Promises", footnote: "Something you said you would do.", isOn: binding(\.promises))
        SettingsToggle("Follow-ups", footnote: "A message or task still waiting on you.", isOn: binding(\.followUps))
        SettingsToggle("Stuck helper", footnote: "When you seem to be going in circles.", isOn: binding(\.stuckHelper))
        SettingsToggle("Screen memory", footnote: "Things Rick noticed on your screen. Needs Time Travel.", isOn: binding(\.screenMemory))
        SettingsToggle("Briefs", isOn: binding(\.brief))
    }

    @ViewBuilder private var briefs: some View {
        if settings.brief {
            SettingsToggle("Morning brief", footnote: "At the first unlock after this time.", isOn: binding(\.morningBrief))
            if settings.morningBrief { SettingsRow("After") { time(binding(\.morningBriefMinute)) } }
            SettingsToggle("End-of-day brief", footnote: "At the first unlock after this time.", isOn: binding(\.eveningBrief))
            if settings.eveningBrief { SettingsRow("After") { time(binding(\.eveningBriefMinute)) } }
        }
    }

    @ViewBuilder private var quiet: some View {
        SettingsToggle("Quiet hours", footnote: "Nothing but urgent items between these times. The rest waits for the brief.", isOn: binding(\.quietHours))
        if settings.quietHours {
            SettingsRow("From") { time(binding(\.quietStartMinute)) }
            SettingsRow("Until") { time(binding(\.quietEndMinute)) }
        }
    }

    @ViewBuilder private var blocked: some View {
        let count = core.proactive.neverCount
        if count > 0 {
            SettingsRow("Blocked suggestions", footnote: "Things you chose Never for this.") {
                Button("Reset \(count)") { core.proactive.forgetBlocks() }
            }
        }
    }

    @ViewBuilder private var history: some View {
        let entries = core.proactive.history.suffix(12).reversed()
        if entries.isEmpty {
            Text("Nothing yet.").settingsFootnote()
        } else {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                ForEach(Array(entries)) { entry in
                    HStack(spacing: RickSpacing.sm) {
                        Text(entry.title).font(.rickCaption).foregroundStyle(Color.rickTextPrimary).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: RickSpacing.sm)
                        Text(Self.outcome(entry)).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).lineLimit(1)
                    }
                }
            }
        }
    }

    private func time(_ minute: Binding<Int>) -> some View {
        SettingsMenu(selection: minute, options: Array(stride(from: 0, to: 1_440, by: 30)), title: Self.clock)
    }

    private static func clock(_ minute: Int) -> String {
        let midnight = Calendar.current.startOfDay(for: .now)
        return (Calendar.current.date(byAdding: .minute, value: minute, to: midnight) ?? midnight).formatted(date: .omitted, time: .shortened)
    }

    private static func name(_ volume: ProactiveVolume) -> String {
        switch volume {
        case .off: String(localized: "Off")
        case .low: String(localized: "Low")
        case .normal: String(localized: "Normal")
        case .high: String(localized: "High")
        }
    }

    private static func footnote(_ volume: ProactiveVolume) -> LocalizedStringKey {
        switch volume {
        case .off: "No suggestions, only urgent items."
        case .low: "A couple a day at most, and only when Rick is very sure."
        case .normal: "A few a day, when Rick is confident. Quiet days show nothing."
        case .high: "More of them, with a lower bar for what is worth saying."
        }
    }

    private static func outcome(_ entry: ProactiveLogEntry) -> String {
        entry.response ?? [entry.decision, entry.reason.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
    }

    private static var test: Suggestion {
        Suggestion(id: "test.\(UUID().uuidString)", kind: .other, urgency: .urgent, confidence: 1,
                   title: String(localized: "This is a test suggestion"),
                   detail: String(localized: "Yes, Not now and Never for this work the way they do on a real one."),
                   expires: .now.addingTimeInterval(3_600),
                   actions: [.init(id: "yes", label: String(localized: "Yes"), role: .primary)])
    }
}
