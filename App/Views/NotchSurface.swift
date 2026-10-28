import SwiftUI

extension Shape {
    /// WindowServer routes mouse and scroll events only to window pixels with
    /// nonzero alpha, and glass or gradient areas count as clear, so events
    /// there fall through to the app behind. A faint fill keeps the whole shape live.
    func hitSurface() -> some View { fill(Color.black.opacity(0.02)) }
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
                shape.fill(Color(white: 0.075))
            } else {
                Color.clear.glassEffect(.regular, in: shape)
            }

            // A truly opaque camera strip, followed by a continuous dark-to-glass fade.
            VStack(spacing: 0) {
                Color.black.frame(height: cameraHeight)
                LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black.opacity(0.88), location: 0.2),
                    .init(color: .black.opacity(0.52), location: 0.58),
                    .init(color: .black.opacity(0.12), location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }

            // Preserve the compact notch's seamless join to the physical camera.
            shape.fill(.black).opacity(isExpanded ? 0 : 1)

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
            VStack(spacing: 18) {
                VStack(spacing: 12) {
                    Text("Rick").font(.rickCaption).padding(.top, 12)
                    Spacer()
                    Text("How can I help?")
                        .font(.system(size: 26, weight: .medium))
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
