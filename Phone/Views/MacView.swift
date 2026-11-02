import SwiftUI

/// The Mac this phone is paired with: how it is reached, whether it is kept awake, and the way to leave it.
struct MacView: View {
    let model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmForget = false
    @State private var showScreen = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    ForEach(rows, id: \.title) { row in
                        HStack {
                            VStack(alignment: .leading) { Text(row.title); Text(row.detail).font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            if row.active { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("In use") }
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if case .offline(let why) = model.link { Text(why).font(.footnote).foregroundStyle(.secondary) }
                }
                Section {
                    Toggle("Keep my Mac awake", isOn: Binding(get: { model.stayAwake != nil }, set: { on in Task { await model.setStayAwake(on) } }))
                        .disabled(!isOnline)
                    if let since = model.stayAwake { Text("On since \(since.formatted(date: .omitted, time: .shortened))").font(.footnote).foregroundStyle(.secondary) }
                } footer: {
                    Text("A sleeping Mac cannot be reached, and there is no way to wake it from here. This keeps it awake for up to 8 hours.")
                }
                Section {
                    Button("Watch my Mac's screen") { showScreen = true }.disabled(!isOnline)
                } footer: {
                    Text("Off until you tap this. Your Mac must already allow Rick to record its screen, and it shows its own recording indicator while this is on.")
                }
                Section {
                    Button("Forget this Mac", role: .destructive) { confirmForget = true }
                } footer: {
                    Text("Your Mac keeps listing this phone until you run rick pair revoke there.")
                }
            }
            .navigationTitle(model.mac?.name ?? "Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fullScreenCover(isPresented: $showScreen) { ScreenView(model: model) }
            #if DEBUG
            .onAppear { showScreen = ProcessInfo.processInfo.environment["RICK_OPEN"] == "screen" }
            #endif
            .confirmationDialog("Forget this Mac?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { model.forget(); dismiss() }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var isOnline: Bool { if case .online = model.link { true } else { false } }

    private var rows: [(title: String, detail: String, active: Bool)] {
        let current = model.link
        return [("Same Wi-Fi", "Fastest, stays on your network", current == .online(.nearby)),
                ("Direct", "Straight to your Mac when away", current == .online(.direct)),
                ("Offline", "Alerts still reach you", { if case .offline = current { true } else { false } }())]
    }
}
