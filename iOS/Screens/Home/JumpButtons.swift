import RDesign
import SwiftUI

/// The jump buttons while the reader is away, in a view of their own so the scroll position changing rebuilds this and not the home screen.
struct JumpLayer: View {
    let transcript: TranscriptHandle
    let thread: ThreadModel
    /// The composer's height, which the buttons sit above.
    let clearance: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if transcript.awayFromLatest {
                JumpButtons(transcript: transcript, thread: thread)
                    .frame(maxWidth: ChatTheme.readableWidth, alignment: .trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, RickSpacing.lg)
                    .padding(.bottom, clearance + RickSpacing.sm)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: RickMotion.pressScale, anchor: .bottomTrailing)))
            }
        }
        .rickAnimation(.morph, value: transcript.awayFromLatest)
    }
}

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
                latest(unseen: thread.unseen)
            }
        }
        .onAppear { thread.trackUnseen(since: since) }
        .onDisappear { thread.trackUnseen(since: nil) }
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
