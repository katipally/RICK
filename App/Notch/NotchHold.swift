import AppKit
import SwiftUI

/// One dialog, panel or popover counted as up over the notch. Releasing twice counts once.
@MainActor
final class NotchHold {
    private weak var host: NotchViewModel?
    private let yielding: Bool

    fileprivate init(_ host: NotchViewModel?, yielding: Bool) {
        self.host = host
        self.yielding = yielding
        host?.dialogChanged(true, yielding: yielding)
    }

    func release() {
        host?.dialogChanged(false, yielding: yielding)
        host = nil
    }
}

extension NotchViewModel {
    /// Holds the panel open until `release()`. For presentations SwiftUI does not own. A dialog that is a window of its own, such as an
    /// AppKit panel, passes `yielding` so the notch drops below it; sheets, popovers and confirmations attach to the notch and sit above it already.
    func hold(yielding: Bool = false) -> NotchHold { NotchHold(self, yielding: yielding) }
}

extension NSSavePanel {
    /// Shows the panel without blocking and holds the notch open until the person answers; also covers `NSOpenPanel`.
    func present(holding host: NotchViewModel?, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        let hold = NotchHold(host, yielding: true)
        begin { response in
            hold.release()
            completion(response)
        }
        // A panel shown without a modal session starts below the level runModal gives it, which can still be under the notch.
        level = max(level, .modalPanel)
    }

    /// Runs the panel modally, holding the notch open for as long as it is up.
    func runModal(holding host: NotchViewModel?) -> NSApplication.ModalResponse {
        let hold = NotchHold(host, yielding: true)
        defer { hold.release() }
        return runModal()
    }
}

extension EnvironmentValues {
    /// The panel's model, so a dialog can hold it open.
    @Entry var notchHost: NotchViewModel?
}

private struct HoldsNotchOpen: ViewModifier {
    let isPresented: Bool
    @Environment(\.notchHost) private var host
    @State private var hold: NotchHold?

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented, initial: true) { _, shown in set(shown) }
            .onDisappear { set(false) }
    }

    private func set(_ shown: Bool) {
        guard shown != (hold != nil) else { return }
        if shown { hold = host?.hold() } else { hold?.release(); hold = nil }
    }
}

extension View {
    /// Keeps the notch panel from collapsing while `isPresented` is true. Use it for what the presentation wrappers below do not cover, such as inline editing.
    func holdsNotchOpen(_ isPresented: Bool) -> some View { modifier(HoldsNotchOpen(isPresented: isPresented)) }

    /// A `confirmationDialog` that holds the notch open while it is up.
    func heldConfirmationDialog<Actions: View, Message: View>(
        _ title: LocalizedStringKey, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic,
        @ViewBuilder actions: () -> Actions, @ViewBuilder message: () -> Message
    ) -> some View {
        confirmationDialog(title, isPresented: isPresented, titleVisibility: titleVisibility, actions: actions, message: message)
            .holdsNotchOpen(isPresented.wrappedValue)
    }

    func heldConfirmationDialog<Actions: View>(
        _ title: LocalizedStringKey, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic, @ViewBuilder actions: () -> Actions
    ) -> some View {
        confirmationDialog(title, isPresented: isPresented, titleVisibility: titleVisibility, actions: actions)
            .holdsNotchOpen(isPresented.wrappedValue)
    }

    /// A `confirmationDialog` for the value in `item`, which it clears on dismissal.
    func heldConfirmationDialog<Item, Actions: View, Message: View>(
        _ title: LocalizedStringKey, item: Binding<Item?>,
        @ViewBuilder actions: @escaping (Item) -> Actions, @ViewBuilder message: @escaping (Item) -> Message
    ) -> some View {
        let shown = Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
        return confirmationDialog(title, isPresented: shown, presenting: item.wrappedValue, actions: actions, message: message)
            .holdsNotchOpen(shown.wrappedValue)
    }

    func heldConfirmationDialog<Item, Actions: View>(
        _ title: LocalizedStringKey, item: Binding<Item?>, @ViewBuilder actions: @escaping (Item) -> Actions
    ) -> some View {
        let shown = Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
        return confirmationDialog(title, isPresented: shown, presenting: item.wrappedValue, actions: actions)
            .holdsNotchOpen(shown.wrappedValue)
    }

    /// A `popover` that holds the notch open while it is up.
    func heldPopover<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        popover(isPresented: isPresented, content: content).holdsNotchOpen(isPresented.wrappedValue)
    }

    /// A `sheet` that holds the notch open while it is up.
    func heldSheet<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        sheet(isPresented: isPresented, content: content).holdsNotchOpen(isPresented.wrappedValue)
    }
}
