import RDesign
import SwiftUI

/// The sidebar over the chat on narrow screens: a floating glass panel on a scrim. It draws nothing while closed.
/// It closes from the scrim, the panel's Close button, a swipe of the panel toward its edge and the accessibility escape gesture.
struct SidebarDrawer: View {
    @Binding var isPresented: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    /// How far the panel has been pulled toward its edge, never negative.
    @GestureState private var pulled: CGFloat = 0
    @State private var width: CGFloat = 0

    /// The share of the screen's width the panel takes, up to a sheet's widest.
    private static let share = 0.85

    /// +1 when the edge the panel closes toward is on the left.
    private var toward: CGFloat { direction == .rightToLeft ? -1 : 1 }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous) }

    private var motion: Animation {
        if reduceMotion { return .easeOut(duration: RickMotion.reducedFade) }
        return isPresented ? .spring(RickMotion.calm) : RickMotion.page
    }

    var body: some View {
        ZStack(alignment: .leading) {
            if isPresented {
                scrim.transition(.opacity)
                panel.transition(reduceMotion ? .opacity : .move(edge: .leading))
            }
        }
        .animation(motion, value: isPresented)
    }

    private var scrim: some View {
        Button { isPresented = false } label: { Color.rickScrim.ignoresSafeArea() }
            .buttonStyle(.plain)
            .accessibilityLabel("Close sidebar")
    }

    private var panel: some View {
        SidebarScreen()
            .containerRelativeFrame(.horizontal) { available, _ in min(available * Self.share, RickSize.sheetMax) }
            .clipShape(shape)
            .rickBarGlass(shape)
            .padding(RickSpacing.sm)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .offset(x: -toward * pulled)
            .simultaneousGesture(pull)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sidebar")
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { isPresented = false }
    }

    /// Only a swipe that is mostly sideways counts, so scrolling the list never moves the panel.
    private var pull: some Gesture {
        DragGesture(minimumDistance: RickSpacing.lg)
            .updating($pulled) { drag, pulled, _ in
                pulled = Self.sideways(drag) ? max(0, -toward * drag.translation.width) : 0
            }
            .onEnded { drag in
                guard Self.sideways(drag) else { return }
                if -toward * drag.translation.width > width / 3 || -toward * drag.predictedEndTranslation.width > width / 2 { isPresented = false }
            }
    }

    private static func sideways(_ drag: DragGesture.Value) -> Bool { abs(drag.translation.width) > abs(drag.translation.height) }
}
