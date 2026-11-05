import SwiftUI

extension Shape {
    /// WindowServer routes mouse and scroll events only to window pixels with
    /// nonzero alpha, and glass or gradient areas count as clear, so events
    /// there fall through to the app behind. A faint fill keeps the whole shape live.
    func hitSurface() -> some View { fill(Color.rickHit) }
}

extension View {
    /// Native glass on any shape, with the hit backing WindowServer needs. Reduce Transparency
    /// swaps the glass for a solid fill. `interactive` adds the press swell for buttons; `tint` is painted
    /// inside clear glass, since tinted glass in a group smears its colour through every neck.
    /// Without a tint a dark scrim, near clear at the top so it reads as the notch's glass and deep at the bottom, sits inside the glass: the system draws glass's lensing and highlights only for a key window,
    /// and the panel is almost never key, so the scrim keeps white content legible over any wallpaper in both states,
    /// and a drawn rim and highlight give an unfocused pill the edge a focused one gets from the system.
    func rickGlass(_ shape: some Shape, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(RickGlass(shape: shape, tint: tint, interactive: interactive))
    }

    /// Scales every `rickGlass` below, glass and content together about their own centres. A plain `scaleEffect`
    /// on glass inside a `GlassEffectContainer` shrinks the glass but leaves its content full size. Nested scales multiply.
    func rickLiquidScale(_ scale: CGFloat) -> some View {
        transformEnvironment(\.rickLiquidScale) { $0 *= scale }
    }

    /// Takes every `rickGlass` below out of its glass group and fades its content, since glass ignores opacity inside a container.
    func rickGlassHidden(_ hidden: Bool) -> some View {
        environment(\.rickGlassHidden, hidden)
    }
}

private extension EnvironmentValues {
    @Entry var rickLiquidScale: CGFloat = 1
    @Entry var rickGlassHidden = false
}

private struct RickGlass<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.rickLiquidScale) private var scale
    @Environment(\.rickGlassHidden) private var hidden

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(shape.fill(tint ?? Color.rickSolidRaised))
                .overlay(shape.stroke(Color.rickStroke))
                .opacity(hidden ? 0 : 1)
                .rickAnimation(hidden ? RickMotion.Pill.fadeOutAnimation : RickMotion.Pill.fadeInAnimation, value: hidden)
                .scaleEffect(scale)
        } else {
            content
                .background(shape.hitSurface())
                .background { shape.fill(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(RickGlassLook.scrim)) }
                .overlay { rim }
                .opacity(hidden ? 0 : 1)
                .rickAnimation(hidden ? RickMotion.Pill.fadeOutAnimation : RickMotion.Pill.fadeInAnimation, value: hidden)
                .scaleEffect(scale)
                .glassEffect(hidden ? .identity : interactive ? .regular.interactive() : .regular, in: shape.scale(scale))
                .shadow(color: hidden ? .clear : .rickShadow, radius: RickGlassLook.shadowRadius, y: RickGlassLook.shadowOffsetY)
        }
    }
}

private extension RickGlass {
    /// The edge lit from above: a faint highlight over the top, and a thin inner stroke along the top edge that is gone by mid-height.
    var rim: some View {
        ZStack {
            shape.fill(LinearGradient(colors: [RickGlassLook.rimSheen, .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.5)))
            shape.stroke(LinearGradient(stops: RickGlassLook.rimStops, startPoint: .top, endPoint: .bottom), lineWidth: RickGlassLook.rimWidth)
        }
        .clipShape(shape)
        .blendMode(.plusLighter)
        .allowsHitTesting(false)
    }
}

/// The camera stays black; the expanded body gradually reveals native glass.
struct NotchSurface: View {
    var isExpanded: Bool
    var topCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat
    var cameraHeight: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var shape: NotchShape {
        NotchShape(topCornerRadius: topCornerRadius, bottomCornerRadius: bottomCornerRadius)
    }

    var body: some View {
        ZStack {
            if reduceTransparency {
                shape.fill(Color.rickSolid)
            } else {
                Color.clear.glassEffect(.regular, in: shape)
            }

            // A truly opaque camera strip, followed by a continuous dark-to-glass fade.
            VStack(spacing: 0) {
                Color.rickNotch.frame(height: cameraHeight)
                LinearGradient(stops: RickGlassLook.bodyFade, startPoint: .top, endPoint: .bottom)
            }

            // Preserve the compact notch's seamless join to the physical camera.
            shape.fill(Color.rickNotch).opacity(isExpanded ? 0 : 1)

        }
        .clipShape(shape)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Preview the material against a desktop-like background without running inference.
#Preview("Dark to Liquid Glass") {
    NotchSurfacePreview()
}

private struct NotchSurfacePreview: View {
    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(white: 0.25), Color(white: 0.7)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: RickSpacing.lg) {
                VStack(spacing: RickSpacing.md) {
                    Text("Rick").font(.rickCaption).padding(.top, RickSpacing.md)
                    Spacer()
                    Text("How can I help?")
                        .font(.rickGreeting)
                    Text("On-device intelligence, a little more fluid.")
                        .font(.rickBody).foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(width: 520, height: 260)
                .background {
                    NotchSurface(isExpanded: true,
                                 topCornerRadius: 20, bottomCornerRadius: 26, cameraHeight: 32)
                }
            }
        }
        .frame(width: 700, height: 430)
        .preferredColorScheme(.dark)
    }
}
