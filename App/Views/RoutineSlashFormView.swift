import SwiftUI

/// The `/routine` form under the composer: what, when, once or repeating with its pattern, and remind or run. Create runs `schedule add` from here, with no model turn.
/// It scrolls inside `maxHeight`, so a small canvas or a long description never pushes it off screen.
struct RoutineSlashFormView: View {
    @Binding var form: RoutineSlashForm
    let maxHeight: CGFloat
    let creating: Bool
    let onCreate: () -> Void
    let onCancel: () -> Void

    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickTextField("What", text: $form.what, lines: 1...4, writingTools: true, focusOnAppear: true) { if form.canCreate, !creating { onCreate() } }
                RickSegmented(label: "What happens", options: [false, true], selection: $form.runs) { $0 ? String(localized: "Rick does it", comment: "Routine form: Rick carries out the task each time") : String(localized: "Remind me", comment: "Routine action: a notice at the time") }
                DatePicker("When", selection: $form.when, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                RickSegmented(label: "How often", options: [false, true], selection: $form.repeats) { $0 ? String(localized: "Repeat", comment: "Routine form: runs again and again") : String(localized: "Once", comment: "Routine schedule: one time") }
                if form.repeats {
                    SettingsMenu(selection: $form.pattern, options: RoutineSlashForm.Pattern.allCases, title: \.title)
                }
                if form.runs {
                    Text("Rick asks you to confirm before it saves. Each time it runs, anything that needs your approval is blocked while you are away.").settingsFootnote()
                }
                HStack {
                    Spacer(minLength: 0)
                    Button("Cancel", action: onCancel).buttonStyle(.rick(.secondary, size: .compact)).keyboardShortcut(.cancelAction)
                    Button("Create", action: onCreate).buttonStyle(.rick(.primary, size: .compact)).disabled(!form.canCreate || creating)
                }
            }
            .padding(RickSpacing.sm)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .rickScrollEdges()
        .frame(height: min(contentHeight, maxHeight))
        .rickGlass(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
    }
}
