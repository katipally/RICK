import SwiftUI

/// The camera stays black; the expanded body gradually reveals native glass.
struct NotchSurface: View {
    var isExpanded: Bool
    var topCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat
    var cameraHeight: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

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
        .overlay { if contrast == .increased { shape.stroke(Color.rickStroke) } }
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
