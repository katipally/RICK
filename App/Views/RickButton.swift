import SwiftUI

/// What a button means, which sets how loud it is.
enum RickButtonRole {
    /// The one action a view is for: accent fill.
    case primary
    /// Any other action: raised surface with a hairline.
    case secondary
    /// Removes or discards something: error tint. A button with `role: .destructive` gets this without asking.
    case destructive
    /// No chrome until hovered, for links and icon buttons.
    case ghost
}

enum RickButtonSize {
    case regular
    /// Tighter padding and the caption font: rows, pills and tray buttons.
    case compact
    /// No chrome, padding or font. The label draws its own box, as a glass pill's hit area does, and the style adds only the press, pointer and disabled states.
    case bare
}

/// The one button look. States: hover brightens, press shrinks (dims under Reduce Motion), disabled fades, and keyboard focus
/// draws the system ring on the button's own shape. With no size given it follows `controlSize`, where small and mini mean `compact`.
struct RickButtonStyle: ButtonStyle {
    var role: RickButtonRole = .secondary
    var size: RickButtonSize?

    func makeBody(configuration: Configuration) -> some View {
        RickButtonBody(configuration: configuration, role: configuration.role == .destructive && role != .ghost ? .destructive : role, size: size)
    }
}

extension ButtonStyle where Self == RickButtonStyle {
    static func rick(_ role: RickButtonRole = .secondary, size: RickButtonSize? = nil) -> RickButtonStyle {
        RickButtonStyle(role: role, size: size)
    }
}

private struct RickButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let role: RickButtonRole
    let size: RickButtonSize?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize
    @State private var hovering = false

    private static let lift = 0.18

    private var resolved: RickButtonSize { size ?? (controlSize == .small || controlSize == .mini ? .compact : .regular) }
    private var lit: Bool { hovering && isEnabled }

    var body: some View {
        Group {
            if resolved == .bare {
                tinted(configuration.label)
            } else {
                chrome
            }
        }
        .rickPress(configuration.isPressed)
        .opacity(isEnabled ? 1 : RickOpacity.disabled)
        .onHover { hovering = $0 }
        .rickAnimation(RickMotion.micro, value: lit)
        .pointerStyle(isEnabled ? PointerStyle.link : nil)
    }

    private var chrome: some View {
        let shape = Capsule()
        let compact = resolved == .compact
        return tinted(configuration.label.font(compact ? Font.rickCaptionMedium : Font.rickRow))
            .padding(.horizontal, compact ? RickSpacing.sm : RickSpacing.md)
            .padding(.vertical, compact ? RickSpacing.xxs : RickSpacing.xs)
            .background(shape.fill(fill))
            .overlay { if let stroke { shape.strokeBorder(stroke, lineWidth: RickSize.hairline) } }
            .contentShape(.interaction, shape)
            .contentShape(.focusEffect, shape)
    }

    /// A ghost button keeps the color its caller set, so a link stays a link.
    @ViewBuilder private func tinted(_ content: some View) -> some View {
        switch role {
        case .primary: content.foregroundStyle(Color.rickOnAccent)
        case .secondary: content.foregroundStyle(Color.rickTextPrimary)
        case .destructive: content.foregroundStyle(Color.rickError)
        case .ghost: content
        }
    }

    private var fill: Color {
        switch role {
        case .primary: lit ? Color.rickAccent.mix(with: Color.rickOnAccent, by: Self.lift) : Color.rickAccent
        case .secondary: lit ? Color.rickSurfaceActive : Color.rickSurfaceHover
        case .destructive: Color.rickError.opacity(lit ? RickOpacity.tint : RickOpacity.wash)
        case .ghost: lit ? Color.rickSurfaceHover : Color.clear
        }
    }

    private var stroke: Color? {
        switch role {
        case .secondary: Color.rickStroke
        case .destructive: Color.rickError.opacity(RickOpacity.edge)
        case .primary, .ghost: nil
        }
    }
}

/// One cell of a tab bar. The selected cell reads primary, and `fillsSelection` also lays a chip behind it for a bar
/// with no sliding pill of its own. The caller sizes the label and adds `.isSelected` to the button.
struct RickTabStyle: ButtonStyle {
    let selected: Bool
    var fillsSelection = false

    func makeBody(configuration: Configuration) -> some View {
        RickTabBody(configuration: configuration, selected: selected, fillsSelection: fillsSelection)
    }
}

private struct RickTabBody: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool
    let fillsSelection: Bool
    @State private var hovering = false

    var body: some View {
        configuration.label
            .foregroundStyle(selected || hovering ? Color.rickTextPrimary : Color.rickTextSecondary)
            .background {
                if fillsSelection { RoundedRectangle(cornerRadius: RickRadius.chip, style: .continuous).fill(Color.rickSurfaceHover).opacity(selected ? 1 : 0) }
            }
            .rickPress(configuration.isPressed)
            .onHover { hovering = $0 }
            .rickAnimation(RickMotion.content, value: selected)
            .rickAnimation(RickMotion.micro, value: hovering)
            .pointerStyle(.link)
    }
}
