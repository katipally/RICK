import RDesign
import RPhone
import SwiftUI

/// An answered, expired or Mac-answered request, compact: what was decided, what it was for, who answered and when. A tap opens the record.
struct ResolvedApprovalCard: View {
    let approval: ApprovalView
    @Environment(AppModel.self) private var app

    private static let time = Date.FormatStyle(date: .omitted, time: .shortened)

    var body: some View {
        Button { app.sheet = .approval(approval.id) } label: {
            HStack(spacing: RickSpacing.md) {
                Image(systemName: look.symbol).font(.rickTabGlyph).foregroundStyle(look.tone.color).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text(verbatim: look.title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                    Text(verbatim: detail).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                }
                Spacer(minLength: RickSpacing.sm)
                Image(systemName: "chevron.forward").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary).flipsForRightToLeftLayoutDirection(true).accessibilityHidden(true)
            }
            .frame(minHeight: RickSize.hitTarget)
            .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Opens the request"))
    }

    private var look: StateLook { approval.state.look }

    private var detail: String {
        let when = approval.decidedAt ?? (approval.state == .expired ? approval.expiresAt : approval.createdAt)
        return "\(approval.action) · \(approval.decidedBy ?? approval.deviceName), \(when.formatted(Self.time))"
    }
}
