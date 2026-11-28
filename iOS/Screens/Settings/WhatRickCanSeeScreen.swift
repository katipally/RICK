import RDesign
import RPhone
import SwiftUI

/// Every source of personal context on this iPhone, with Rick's switch for it, where iOS stands on it and what leaves the phone when it is used. Reached from Settings and from Rick's panel.
struct WhatRickCanSeeScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var access = ContextAccessModel()
    @State private var on = Dictionary(uniqueKeysWithValues: ContextSource.allCases.map { ($0, ContextConsent.shared.isOn($0)) })

    var body: some View {
        List {
            Section {
                Text("Rick reads nothing here until you turn it on, and then only while a request you make needs it. What it reads goes to the model you chose, which may run off this iPhone. Turning a switch off stops it at once.")
                    .font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            }
            .listRowBackground(Color.rickSurface)
            ForEach(ContextSource.allCases) { source in row(source) }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .readableColumn()
        .background(Color.rickSolid)
        .navigationTitle("What Rick can see")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) { if scenePhase == .active { await access.refresh() } }
    }

    private func row(_ source: ContextSource) -> some View {
        let state = access.access[source]
        let binding = Binding(get: { on[source] ?? false }, set: { value in
            on[source] = value
            ContextConsent.shared.set(source, on: value)
            if value, state == .notAsked { Task { await access.request(source) } }
        })
        return Section {
            Toggle(isOn: binding) { Label { Text(title(source)) } icon: { Image(systemName: symbol(source)) } }
            if let status = status(state) {
                Text(status).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
            if on[source] == true, state == .denied {
                Button { access.openSettings() } label: { Text("Open Settings").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                    .buttonStyle(.rick(.secondary))
            }
        } footer: {
            Text(sent(source))
        }
        .listRowBackground(Color.rickSurface)
    }

    private func status(_ state: OSAccess?) -> LocalizedStringKey? {
        switch state {
        case .allowed: "Allowed in iOS"
        case .limited: "Limited access in iOS"
        case .denied: "Not allowed in iOS. Rick cannot read it until you allow it in Settings."
        case .notAsked: "iOS asks you when you turn this on."
        case .asked: "iOS was asked. You can change which Health data Rick reads in Settings, Health, Data Access."
        case .unavailable: "Not available on this device."
        case .notNeeded, nil: nil
        }
    }

    private func title(_ source: ContextSource) -> LocalizedStringKey {
        switch source {
        case .calendar: "Calendar"
        case .reminders: "Reminders"
        case .location: "Location"
        case .contacts: "Contacts"
        case .steps: "Steps"
        case .sleep: "Sleep"
        case .heartRate: "Resting heart rate"
        case .focus: "Focus"
        case .visualIntelligence: "Visual Intelligence"
        }
    }

    private func symbol(_ source: ContextSource) -> String {
        switch source {
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .location: "location"
        case .contacts: "person.crop.circle"
        case .steps: "figure.walk"
        case .sleep: "bed.double"
        case .heartRate: "heart"
        case .focus: "moon"
        case .visualIntelligence: "camera.viewfinder"
        }
    }

    /// What goes to the model when the source is used.
    private func sent(_ source: ContextSource) -> LocalizedStringKey {
        switch source {
        case .calendar: "When you ask about your schedule, the title, time, place and notes of the events Rick looks at. Rick can also add and change events when you ask."
        case .reminders: "When you ask about your reminders, their titles, dates and notes. Rick can also add and complete them when you ask."
        case .location: "Only when you ask something that depends on where you are, and only while Rick is open: your place to about a kilometre. Rick keeps no location history. Places you name, such as home, stay on this iPhone."
        case .contacts: "A name you mention is looked up here. For the people that match, at most five: name, organization, up to two numbers and up to two email addresses."
        case .steps: "Steps per day, for up to 14 days, when you ask about your activity. Rick never writes to Health."
        case .sleep: "Hours asleep per day, for up to 14 days, when you ask about your sleep. Rick never writes to Health."
        case .heartRate: "Resting heart rate per day, for up to 14 days, when you ask. Numbers only, no advice. Rick never writes to Health."
        case .focus: "Nothing. Rick checks whether a Focus is on and keeps its own pings quiet while it is. This stays on this iPhone."
        case .visualIntelligence: "When you choose Ask Rick in iPhone's visual search, the picture and the labels iOS found are sent to Rick in a new message, and from there to the model you chose. Nothing is shared before you choose it."
        }
    }
}
