import SwiftUI

/// The admin helper row of "keep awake with the lid closed": install it, approve it, or see that it is ready. `remove` adds a Remove button once it is.
struct LidHelperRow: View {
    let lid: LidHelperControl
    var remove: (() -> Void)?

    var body: some View {
        SettingsRow("Admin helper", footnote: "Asks for your password once, in System Settings.") {
            switch lid.state {
            case .notInstalled: Button("Install") { lid.install() }
            case .needsApproval: Button("Approve in System Settings") { lid.openSystemSettings() }
            case .ready:
                HStack(spacing: RickSpacing.sm) {
                    StatusLabel(text: "Ready", tone: .success)
                    if let remove { Button("Remove", action: remove) }
                }
            case .failed(let message):
                VStack(alignment: .trailing, spacing: RickSpacing.xs) {
                    StatusLabel(text: "\(message)", tone: .error)
                    Button("Try again") { lid.install() }
                }
            }
        }
    }
}
