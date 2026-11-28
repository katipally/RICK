import RDesign
import SwiftUI

/// Two glass discs at the trailing edge, above the composer, while the reader is far from the newest row: one up to the person's previous message, one down to the latest.
/// Replies that came in while the reader was away turn the lower disc into a capsule with their count. Shown only while away, so the glass is not laid over the transcript the rest of the time.
struct JumpButtons: View {
    let transcript: TranscriptHandle
    let thread: ThreadModel

    var body: some View {
        let since = transcript.awaySince
        RickGlassGroup {
            VStack(alignment: .trailing, spacing: RickSpacing.sm) {
                Button { transcript.jumpToPreviousTurn(in: thread.rows) } label: {
                    RickGlassIcon(systemName: "arrow.up.to.line", label: "Previous message")
                }
                .buttonStyle(.plain)
                latest(unseen: thread.rows.count { $0.sentAt > since && $0.kind != .user && $0.kind != .system })
            }
        }
    }

    @ViewBuilder
    private func latest(unseen: Int) -> some View {
        Button { transcript.jumpToLatest() } label: {
            if unseen > 0 {
                HStack(spacing: RickSpacing.xs) {
                    Image(systemName: "chevron.down")
                    Text(unseen, format: .number)
                }
                .font(.rickRowEmphasis)
                .foregroundStyle(Color.rickTextPrimary)
                .padding(.horizontal, RickSpacing.lg)
                .frame(minHeight: RickSize.hitTarget)
                .rickBarGlass(Capsule(), interactive: true)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Latest, \(unseen) new"))
            } else {
                RickGlassIcon(systemName: "chevron.down", label: "Jump to latest")
            }
        }
        .buttonStyle(.plain)
    }
}
