import SwiftUI

/// The admin helper row of "keep awake with the lid closed": one status and one button. Approve also covers Rick Keeper, since both are allowed on the same Login Items page.
/// `remove` adds a Remove button once the helper is ready.
struct LidHelperRow: View {
    let lid: LidHelperControl
    var keeperNeedsApproval = false
    var remove: (() -> Void)?

    var body: some View {
        SettingsRow("Admin helper", footnote: "Asks for your password once, in System Settings.") {
            if keeperNeedsApproval, lid.state != .needsApproval {
                Button("Approve in System Settings") { lid.openSystemSettings() }
            } else {
                switch lid.state {
                case .missing: StatusLabel(text: "This build has no admin helper. Install a full build of Rick.", tone: .warning)
                case .notInstalled: Button("Install") { lid.install() }
                case .needsApproval: Button("Approve in System Settings") { lid.openSystemSettings() }
                case .ready:
                    HStack(spacing: RickSpacing.sm) {
                        StatusLabel(text: "Ready", tone: .success)
                        if let remove { Button("Remove", role: .destructive, action: remove) }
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
}
