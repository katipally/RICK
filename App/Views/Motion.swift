import SwiftUI

enum RickMotion {
    /// Notch open, close and tab-driven resize. One curve so shape, header pill and tray agree.
    static let panel = Animation.smooth(duration: 0.36)
    /// Opacity changes should settle without the velocity of a resize spring.
    static let content = Animation.easeInOut(duration: 0.22)
    /// Hover and small toggles.
    static let micro = Animation.snappy(duration: 0.16)
}

extension View {
    func rickAnimation<V: Equatable>(_ animation: Animation, value: V) -> some View {
        modifier(RickAnimation(animation: animation, value: value))
    }
}

private struct RickAnimation<V: Equatable>: ViewModifier {
    let animation: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? .easeInOut(duration: 0.15) : animation, value: value)
    }
}
