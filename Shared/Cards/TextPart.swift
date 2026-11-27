import RCore
import SwiftUI

struct TextPart: View {
    let node: WidgetNode
    @State private var expanded = false
    @State private var overflows = false
    @State private var clamped: CGFloat = 0
    @State private var probe: CGFloat = 0

    private static let lines = 6

    private var clampable: Bool { node.style == nil || node.style == .body || node.style == .caption }

    private var font: Font {
        switch node.style {
        case .title?: Font.rickRowEmphasis
        case .caption?: Font.rickCaption
        case .mono?: Font.rickMono
        default: Font.rickBody
        }
    }

    var body: some View {
        let text = node.text ?? ""
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            Text(text).font(font).textSelection(.enabled)
                .lineLimit(clampable && !expanded ? Self.lines : nil)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { if clampable { measure(text) } }
            if overflows {
                Button(expanded ? "Show less" : "Show more") { expanded.toggle() }
                    .buttonStyle(.rick(.ghost, size: .bare)).font(Font.rickCaption.weight(.medium)).foregroundStyle(Color.rickAccent)
                    .accessibilityHint(expanded ? "Collapses the text" : "Shows all the text")
            }
        }
    }

    /// One extra line past the clamp reveals overflow without laying out the whole text, so a huge text costs seven lines while collapsed.
    private func measure(_ text: String) -> some View {
        ZStack(alignment: .topLeading) {
            Text(text).font(font).lineLimit(Self.lines).fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { clamped = $0; overflows = probe > clamped + 0.5 }
            Text(text).font(font).lineLimit(Self.lines + 1).fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { probe = $0; overflows = probe > clamped + 0.5 }
        }
        .hidden().accessibilityHidden(true).allowsHitTesting(false)
    }
}
