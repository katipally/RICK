// Cards shared with the Mac see the design tokens through this one import, as on the Mac.
@_exported import RDesign
import SwiftUI

extension View {
    /// Liquid Glass for the navigation and action layer: header buttons, the status capsule, sheet actions. Never for rows, cards or anything inside a scrolling container.
    /// Reduce Transparency swaps the glass for a solid raised fill with a hairline, and Increased Contrast adds the hairline to the glass.
    /// `tint` is painted inside clear glass, because tinted glass in a group smears its color through every neck. `interactive` adds the press swell for buttons.
    func rickBarGlass(_ shape: some Shape, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(RickBarGlass(shape: shape, tint: tint, interactive: interactive))
    }

    /// Scales every `rickBarGlass` below, glass and content together about their own centers. A plain `scaleEffect` on glass inside a `RickGlassGroup`
    /// shrinks the glass but leaves its content full size. Nested scales multiply.
    func rickBarGlassScale(_ scale: CGFloat) -> some View {
        transformEnvironment(\.rickBarGlassScale) { $0 *= scale }
    }
}

/// The one container the system provides for glass: shapes inside it within `spacing` of each other melt into one liquid surface, and render in one pass.
/// One per header or control, never nested and never around a scrolling container.
struct RickGlassGroup<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    init(spacing: CGFloat = RickLiquid.mergeDistance, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        GlassEffectContainer(spacing: spacing) { content }
    }
}

/// An icon on its own glass circle, at least a touch target across and growing with text size up to a cap, since a glyph this size is not text.
/// The label is what VoiceOver says. Use it as the label of a `Button` or a `Menu`; `RickGlassIconButton` is the plain button.
/// `badge` draws a dot in that color at the top trailing corner, inside the glass, since glass paints over anything laid on top of it.
struct RickGlassIcon: View {
    let systemName: String
    let label: LocalizedStringKey
    var badge: Color?

    var body: some View {
        RickGlassGlyph(badge: badge) {
            Image(systemName: systemName)
                .font(.rickInputGlyph)
                .foregroundStyle(Color.rickTextPrimary)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityLabel(label)
    }
}

/// Rick's mark on its own glass circle, the size of `RickGlassIcon`.
struct RickGlassMarkIcon: View {
    let label: LocalizedStringKey
    var state: RickMarkState = .idle
    var badge: Color?

    var body: some View {
        RickGlassGlyph(badge: badge) { RickMarkView(state: state, size: StatusCapsuleSize.mark) }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .accessibilityLabel(label)
    }
}

struct RickGlassIconButton: View {
    let systemName: String
    let label: LocalizedStringKey
    let action: @MainActor () -> Void

    var body: some View {
        Button(action: action) { RickGlassIcon(systemName: systemName, label: label) }
            .buttonStyle(.plain)
    }
}

/// Sized here so the cap on text size reaches the metric it scales.
private struct RickGlassGlyph<Content: View>: View {
    let badge: Color?
    @ViewBuilder let content: Content
    @ScaledMetric(relativeTo: .body) private var side = RickSize.hitTarget

    var body: some View {
        let extent = max(side, RickSize.hitTarget)
        content
            .frame(width: extent, height: extent)
            .overlay(alignment: .topTrailing) {
                if let badge {
                    Circle().fill(badge).frame(width: RickSize.dot, height: RickSize.dot)
                        .padding(extent * 0.18)
                        .accessibilityHidden(true)
                }
            }
            .rickBarGlass(Circle(), interactive: true)
    }
}

private extension EnvironmentValues {
    @Entry var rickBarGlassScale: CGFloat = 1
}

private struct RickBarGlass<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.rickBarGlassScale) private var scale

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(shape.fill(tint ?? Color.rickSolidRaised))
                .overlay(shape.stroke(Color.rickStroke, lineWidth: RickSize.hairline))
                .scaleEffect(scale)
        } else {
            content
                .background(shape.fill(tint ?? Color.clear))
                .overlay { if contrast == .increased { shape.stroke(Color.rickStroke, lineWidth: RickSize.hairline) } }
                .scaleEffect(scale)
                .glassEffect(interactive ? .regular.interactive() : .regular, in: shape.scale(scale))
        }
    }
}
