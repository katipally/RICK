import RDesign
import SwiftUI

/// The frame the three sheets share: the system bar with the title and Close, content that scrolls, and actions pinned under it.
/// At accessibility text sizes the actions are tall enough to hide the content, so they scroll with it instead.
/// The sheet opens as tall as its content and can be pulled to the large size, so it fits a short request and scrolls a long one.
struct RickSheet<Content: View, Actions: View>: View {
    private let title: LocalizedStringKey
    private let content: Content
    private let actions: Actions?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var contentHeight: CGFloat = 0
    @State private var actionsHeight: CGFloat = 0
    @State private var insets: CGFloat = 0

    private init(title: LocalizedStringKey, content: Content, actions: Actions?) {
        self.title = title
        self.content = content
        self.actions = actions
    }

    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions) {
        self.init(title: title, content: content(), actions: actions())
    }

    private var pinsActions: Bool { !typeSize.isAccessibilitySize }

    private var detents: Set<PresentationDetent> {
        contentHeight > 0 ? [.height(contentHeight + (pinsActions ? actionsHeight : 0) + insets), .large] : [.medium, .large]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: RickSpacing.lg) {
                    content
                    if !pinsActions, let actions { actions }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(RickSpacing.lg)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaBar(edge: .bottom, spacing: 0) {
                if pinsActions, let actions {
                    actions
                        .padding(RickSpacing.lg)
                        .frame(maxWidth: .infinity)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { actionsHeight = $0 }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top + $0.safeAreaInsets.bottom } action: { insets = $0 }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Close", role: .close) { dismiss() } } }
        }
        .presentationDetents(detents)
        .presentationBackground(Color.rickSolid) // the default glass shows the thread's bubbles through the sheet, which dims text over them
        .presentationDragIndicator(.visible)
    }
}

extension RickSheet where Actions == EmptyView {
    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.init(title: title, content: content(), actions: nil)
    }
}

extension View {
    /// The work model polls only while a screen shows something that moves, and a sheet shows it only while presented.
    func liveWhilePresented(_ live: Bool, work: WorkModel) -> some View {
        modifier(LiveWhilePresented(live: live, work: work))
    }
}

private struct LiveWhilePresented: ViewModifier {
    let live: Bool
    let work: WorkModel
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: live, initial: true) { _, on in work.setLiveInterest(on, owner: owner) }
            .onDisappear { work.setLiveInterest(false, owner: owner) }
    }
}

/// Why the last action did not go through, in the model's words. Nothing when there is nothing to say.
struct SheetFailure: View {
    let text: String?

    var body: some View {
        if let text {
            Label { Text(verbatim: text) } icon: { Image(systemName: RickTone.error.symbol) }
                .font(.rickFootnote)
                .foregroundStyle(Color.rickError)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
