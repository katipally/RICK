import RDesign
import SwiftUI

/// Rick's presence in the header: a glass avatar holding the mark, overlapping a glass capsule with Rick's name and what he is doing.
/// Its two glass shapes melt together inside the header's `RickGlassGroup`, so it does not make a container of its own.
/// It speaks as one element, "Rick, working, exporting attachments", and takes its tap and hint from the button that wraps it.
struct StatusCapsule: View {
    let title: String
    /// The live step, or nil when there is nothing to say.
    let status: String?
    let state: RickMarkState
    /// Colors a dot before the status. The status text carries the meaning, so the dot is hidden from VoiceOver.
    var tone: RickTone?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .footnote) private var minWidth = RickSize.sheetMin / 2
    @ScaledMetric(relativeTo: .footnote) private var dot = RickSize.dot

    var body: some View {
        VStack(spacing: -RickSpacing.md) {
            Avatar(state: state)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .zIndex(1)
            VStack(spacing: 0) {
                HStack(spacing: RickSpacing.xxs) {
                    Text(title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                    RickChevron(open: false)
                }
                ZStack {
                    if let status {
                        HStack(spacing: RickSpacing.xs) {
                            if let tone {
                                Circle().fill(tone.color).frame(width: dot, height: dot).accessibilityHidden(true)
                            }
                            Text(status)
                                .font(.rickFootnote)
                                .foregroundStyle(Color.rickTextSecondary)
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, RickSpacing.hair)
                        .id(status)
                        .transition(RickMotion.swap(reduceMotion: reduceMotion))
                    }
                }
            }
            .padding(.top, RickSpacing.md + RickSpacing.xs)
            .padding(.bottom, RickSpacing.sm)
            .padding(.horizontal, RickSpacing.lg)
            .frame(minWidth: minWidth)
            .rickBarGlass(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
        }
        .rickAnimation(RickMotion.panel, value: status)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
    }

    private var spokenLabel: String {
        [title, stateName, status].compactMap { $0 }.joined(separator: ", ")
    }

    private var stateName: String? {
        switch state {
        case .idle: nil
        case .working: String(localized: "working")
        case .needsYou: String(localized: "needs your OK")
        case .complete: String(localized: "done")
        case .error: String(localized: "problem")
        }
    }

    /// Sized here so the cap on text size reaches the metric it scales.
    private struct Avatar: View {
        let state: RickMarkState
        @ScaledMetric(relativeTo: .body) private var side = StatusCapsuleSize.avatar

        var body: some View {
            RickMarkView(state: state, size: StatusCapsuleSize.mark)
                .frame(width: side, height: side)
                .rickBarGlass(Circle())
        }
    }
}
