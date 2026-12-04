#if canImport(UIKit)
import UIKit
typealias PlatformColor = UIColor
#else
import AppKit
typealias PlatformColor = NSColor
#endif
import SwiftUI

#if canImport(UIKit)
public extension UIColor {
    /// One role, four values: Light and Dark, each with its Increased Contrast value, resolved against the traits it is drawn in.
    static func rick(light: UIColor, dark: UIColor, lightHigh: UIColor, darkHigh: UIColor) -> UIColor {
        UIColor { traits in
            switch (traits.userInterfaceStyle == .dark, traits.accessibilityContrast == .high) {
            case (true, true): darkHigh
            case (false, true): lightHigh
            case (true, false): dark
            case (false, false): light
            }
        }
    }
}
#else
public extension NSColor {
    /// One role, four values: Light and Dark, each with its Increased Contrast value, resolved against the appearance it is drawn in.
    /// The high-contrast names must be offered to `bestMatch`, or an Increased Contrast appearance matches its plain twin.
    static func rick(light: NSColor, dark: NSColor, lightHigh: NSColor, darkHigh: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: appearances) {
            case .accessibilityHighContrastDarkAqua: darkHigh
            case .accessibilityHighContrastAqua: lightHigh
            case .darkAqua: dark
            default: light
            }
        }
    }
    private static let appearances: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]

    /// WCAG relative luminance of a color already in sRGB: 0 for black, 1 for white.
    fileprivate var relativeLuminance: CGFloat {
        func linear(_ channel: CGFloat) -> CGFloat { channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(redComponent) + 0.7152 * linear(greenComponent) + 0.0722 * linear(blueComponent)
    }
}
#endif

private extension Color {
    static func role(light: PlatformColor, dark: PlatformColor, lightHigh: PlatformColor, darkHigh: PlatformColor) -> Color {
        #if canImport(UIKit)
        Color(uiColor: .rick(light: light, dark: dark, lightHigh: lightHigh, darkHigh: darkHigh))
        #else
        Color(nsColor: .rick(light: light, dark: dark, lightHigh: lightHigh, darkHigh: darkHigh))
        #endif
    }

    /// Ink that reads on the surface behind it: white at `dark` in Dark, black at `light` in Light, and the `High` alphas under Increased Contrast.
    static func ink(dark: CGFloat, light: CGFloat, darkHigh: CGFloat, lightHigh: CGFloat) -> Color {
        role(light: PlatformColor(white: 0, alpha: light), dark: PlatformColor(white: 1, alpha: dark), lightHigh: PlatformColor(white: 0, alpha: lightHigh), darkHigh: PlatformColor(white: 1, alpha: darkHigh))
    }

    /// Black at `alpha` in both appearances, since it sits over arbitrary wallpaper, and at `high` under Increased Contrast.
    static func shade(_ alpha: CGFloat, high: CGFloat) -> Color {
        let normal = PlatformColor(white: 0, alpha: alpha), deep = PlatformColor(white: 0, alpha: high)
        return role(light: normal, dark: normal, lightHigh: deep, darkHigh: deep)
    }
}

private extension PlatformColor {
    #if canImport(UIKit)
    static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> PlatformColor { PlatformColor(red: r, green: g, blue: b, alpha: 1) }
    #else
    static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> PlatformColor { PlatformColor(srgbRed: r, green: g, blue: b, alpha: 1) }
    #endif
}

/// Semantic palette: every color in the app is a role below, each with a Light and a Dark value and an Increased Contrast value for each.
/// The notch panel forces Dark because it extends the black hardware notch; the roles still resolve, so a view hosted anywhere else follows the system appearance.
/// Ratios in comments are WCAG contrast over glass that reads mid gray (sRGB 0.5) on a white wallpaper, the case the scrim exists for.
public extension Color {
    // Status. Dark error is 4.5:1 on the pill and its high-contrast value 8.6:1.
    static let rickError = Color.role(light: .rgb(0.78, 0.12, 0.12), dark: .rgb(1.0, 0.48, 0.48), lightHigh: .rgb(0.6, 0, 0), darkHigh: .rgb(1.0, 0.62, 0.62))
    static let rickSuccess = Color.role(light: .rgb(0.06, 0.45, 0.20), dark: .rgb(0.4, 0.85, 0.5), lightHigh: .rgb(0, 0.34, 0.13), darkHigh: .rgb(0.55, 0.93, 0.62))
    static let rickWarning = Color.role(light: .rgb(0.62, 0.36, 0.0), dark: .rgb(1.0, 0.75, 0.3), lightHigh: .rgb(0.46, 0.26, 0), darkHigh: .rgb(1.0, 0.84, 0.5))
    /// The system accent, which carries its own Increased Contrast value.
    #if canImport(UIKit)
    static let rickAccent = Color.accentColor
    static let rickLink = Color.accentColor
    #else
    static let rickAccent = Color(nsColor: .controlAccentColor)
    static let rickLink = Color(nsColor: .controlAccentColor)
    #endif
    /// Content on an accent, status or other saturated fill. Already the most contrast white can give.
    static let rickOnAccent = Color.white
    /// Content on the system accent itself. White, unless the person's accent is so light that white falls under 3:1 against it (Yellow, Orange, Green, a light Graphite), when it is black.
    #if canImport(UIKit)
    static let rickOnSystemAccent = rickOnAccent
    #else
    static let rickOnSystemAccent = Color(nsColor: NSColor(name: nil) { appearance in
        var color = NSColor.white
        appearance.performAsCurrentDrawingAppearance {
            let luminance = NSColor.controlAccentColor.usingColorSpace(.sRGB)?.relativeLuminance ?? 0
            color = 1.05 / (luminance + 0.05) < 3 ? .black : .white
        }
        return color
    })
    #endif

    // Surfaces. Each step is a little brighter (Dark) or darker (Light) than the one behind it, and further apart under Increased Contrast.
    /// Card / pill / row fill, bright enough to separate from the black body.
    static let rickSurface = Color.ink(dark: 0.08, light: 0.05, darkHigh: 0.12, lightHigh: 0.08)
    static let rickSurfaceHover = Color.ink(dark: 0.13, light: 0.08, darkHigh: 0.17, lightHigh: 0.12)
    /// Raised surface: user bubbles, selected states, the pressed or on end of a control.
    static let rickSurfaceActive = Color.ink(dark: 0.15, light: 0.11, darkHigh: 0.2, lightHigh: 0.16)
    /// A recess in a surface: code and detail wells, task rows.
    static let rickWell = Color.role(light: PlatformColor(white: 0, alpha: 0.06), dark: PlatformColor(white: 0, alpha: 0.3), lightHigh: PlatformColor(white: 0, alpha: 0.1), darkHigh: PlatformColor(white: 0, alpha: 0.5))
    /// Hairline stroke that keeps surfaces from dissolving into the background. About 1.3:1 normally, so Increased Contrast lifts it to 3.4:1 or more against a raised surface.
    static let rickStroke = Color.ink(dark: 0.10, light: 0.12, darkHigh: 0.5, lightHigh: 0.5)
    /// Solid stand-ins for the notch body and for glass when Reduce Transparency is on.
    static let rickSolid = Color.role(light: PlatformColor(white: 0.96, alpha: 1), dark: PlatformColor(white: 0.075, alpha: 1), lightHigh: PlatformColor(white: 0.96, alpha: 1), darkHigh: PlatformColor(white: 0, alpha: 1))
    static let rickSolidRaised = Color.role(light: PlatformColor(white: 1, alpha: 1), dark: PlatformColor(white: 0.15, alpha: 1), lightHigh: PlatformColor(white: 1, alpha: 1), darkHigh: PlatformColor(white: 0.15, alpha: 1))

    // Overlays, the same in both appearances: the glass sits over arbitrary wallpaper, so it needs the same dimming either way.
    /// Dims the backdrop under glass so light content keeps 4.5:1 over a white wallpaper, where glass alone reads mid gray.
    static let rickScrim = Color.shade(0.55, high: 0.78)
    /// The physical notch, already black.
    static let rickNotch = Color.black
    /// Nearly clear but not zero: WindowServer only routes events to pixels with some alpha. Never seen, so it has no contrast value.
    static let rickHit = Color.black.opacity(0.02)
    static let rickShadow = Color.shade(0.4, high: 0.6)

    // Text. Tertiary holds 5.4:1 on a surface over the pill's glass. Under Increased Contrast every text role holds 6.6:1 or more on every surface over glass, and 4.6:1 even where glass reads white.
    /// Body text and titles.
    static let rickTextPrimary = Color.ink(dark: 0.92, light: 0.88, darkHigh: 1, lightHigh: 1)
    /// Supporting text: metadata, subtitles, row detail.
    static let rickTextSecondary = Color.ink(dark: 0.74, light: 0.66, darkHigh: 0.9, lightHigh: 0.82)
    /// De-emphasized text: timestamps, empty states.
    static let rickTextTertiary = Color.ink(dark: 0.70, light: 0.58, darkHigh: 0.84, lightHigh: 0.74)
    /// What an empty field shows until you type.
    static let rickPlaceholder = rickTextTertiary
    /// A person's avatar fill, from a hue of 0 to 1 derived from their name. Dark enough for `rickOnAccent` initials: 4.1:1 at its lightest hue, yellow, past the 3:1 large text needs.
    static func rickIdentity(hue: Double) -> Color { Color(hue: hue, saturation: 0.5, brightness: 0.5) }
    /// Inline code.
    static let rickCodeText = Color.role(light: .rgb(0.10, 0.25, 0.55), dark: .rgb(0.85, 0.9, 1.0), lightHigh: .rgb(0, 0.14, 0.4), darkHigh: .rgb(0.93, 0.96, 1.0))
}

/// Ink drawn straight on the screen, over whatever is there, so it is the same in both appearances. The Okabe-Ito hues stay apart for the
/// common color vision deficiencies, and each holds 5.4:1 or more against `halo`, the dark edge that lets it read on any content.
public enum RickInk {
    public static let red = Color(.sRGB, red: 0.835, green: 0.369, blue: 0)
    public static let orange = Color(.sRGB, red: 0.902, green: 0.624, blue: 0)
    public static let yellow = Color(.sRGB, red: 0.941, green: 0.894, blue: 0.259)
    public static let green = Color(.sRGB, red: 0, green: 0.62, blue: 0.451)
    public static let blue = Color(.sRGB, red: 0.337, green: 0.706, blue: 0.914)
    public static let purple = Color(.sRGB, red: 0.8, green: 0.475, blue: 0.655)
    /// Increased Contrast makes the edge nearly opaque.
    public static let halo = Color.shade(0.6, high: 0.9)
}

/// What a message, status or card part means, so the same meaning always gets the same color and glyph.
public enum RickTone: Sendable {
    case neutral, success, warning, error, accent

    public var color: Color {
        switch self {
        case .neutral: .rickTextSecondary
        case .success: .rickSuccess
        case .warning: .rickWarning
        case .error: .rickError
        case .accent: .rickAccent
        }
    }

    public var symbol: String {
        switch self {
        case .neutral: "info.circle"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "exclamationmark.circle.fill"
        case .accent: "info.circle.fill"
        }
    }
}

/// Type scale: each role is a system text style plus a weight, so it follows the system text size where macOS supports it.
/// On macOS a style's default size is fixed (body 13, callout 12, subheadline 11, footnote 10), and none of these goes below footnote.
public extension Font {
    static let rickTitle = Font.system(.title3, weight: .semibold)
    static let rickBody = Font.system(.body)
    static let rickRow = Font.system(.callout, weight: .medium)
    /// A pill's status text, about a third of the pill's height.
    static let rickStatus = Font.system(.title2)
    /// What you type in the composer, about a third of its height.
    static let rickInput = Font.system(.title3)
    /// The glyph in a composer or attach button: title2's default 17pt is a little over a third of the button's height.
    static let rickInputGlyph = Font.system(.title2, weight: .medium)
    static let rickCaption = Font.system(.subheadline)
    static let rickFootnote = Font.system(.footnote)
    static let rickGreeting = Font.system(.largeTitle, weight: .medium)
    static let rickRowEmphasis = Font.system(.callout, weight: .semibold)
    static let rickCaptionMedium = Font.system(.subheadline, weight: .medium)
    /// Small SF Symbol glyphs inside tray buttons and pills.
    static let rickGlyph = Font.system(.footnote, weight: .semibold)
    /// A feature icon at the head of a card.
    static let rickIcon = Font.system(.title)
    static let rickMono = Font.system(.subheadline, design: .monospaced)
    /// The x on a close or cancel button.
    static let rickClose = Font.system(.footnote, weight: .semibold)
    /// Settings tab glyph and label.
    static let rickTabGlyph = Font.system(.title3, weight: .medium)
    /// A card's lead line, like a flashcard face.
    static let rickLead = Font.system(.title3, weight: .medium)
    /// A card's headline number.
    static let rickDisplay = Font.system(.largeTitle, weight: .semibold)
}

#if !canImport(UIKit)
public extension NSFont {
    /// `rickBody` for the AppKit text view that must match it, scaled with the same text size.
    static var rickBody: NSFont { .preferredFont(forTextStyle: .body) }
    /// `rickCaption` for the AppKit field that must match it.
    static var rickCaption: NSFont { .preferredFont(forTextStyle: .subheadline) }
    /// `rickInput` for the composer's text view.
    static var rickInput: NSFont { .preferredFont(forTextStyle: .title3) }
}
#endif

/// Corner-radius scale. Three steps: controls (badges, pills, small buttons),
/// cards (rows, surfaces), panels (composer, large containers). `chip` and `inset`
/// bracket `control` for tiny tags and padded settings rows; `attach` is the
/// attachment card; `pill` exceeds any height so a rounded rectangle reads as a capsule.
public enum RickRadius {
    public static let chip: CGFloat = 6
    public static let control: CGFloat = 8
    public static let inset: CGFloat = 10
    public static let card: CGFloat = 12
    public static let panel: CGFloat = 20
    public static let attach: CGFloat = 26
    public static let pill: CGFloat = 100
}

/// Opacity steps for state and tint, so identical meanings fade by identical amounts.
public enum RickOpacity {
    /// Anything that cannot be used right now.
    public static let disabled = 0.4
    /// Present but set back: a struck item, an unselected series, a pending step.
    public static let dimmed = 0.55
    /// A pressed control under Reduce Motion, where it dims instead of shrinking.
    public static let pressed = 0.6
    /// A tint's quiet fill behind a notice or row.
    public static let wash = 0.12
    /// A tint's selected or hovered fill.
    public static let tint = 0.2
    /// A tint's border, and a progress fill.
    public static let edge = 0.4
    /// A tint's outline.
    public static let outline = 0.7
}

/// Spacing scale for padding and stack gaps.
public enum RickSpacing {
    public static let hair: CGFloat = 2
    public static let xxs: CGFloat = 4
    public static let xs: CGFloat = 6
    public static let sm: CGFloat = 8
    public static let md: CGFloat = 12
    public static let lg: CGFloat = 16
    public static let xl: CGFloat = 24
}

/// Fixed control geometry, in points, for Settings.
public enum RickSize {
    /// Stroke of a card or control outline.
    public static let hairline: CGFloat = 1
    /// A notch header tab: its icon box.
    public static let notchTab = CGSize(width: 30, height: 26)
    /// A row action's icon button.
    public static let iconAction: CGFloat = 24
    /// The drawn box of a close, dismiss or remove x.
    public static let closeButton: CGFloat = iconAction
    /// The least a pointer target takes, however small its glyph draws.
    public static let minHit: CGFloat = 28
    /// The icon column of a list row.
    public static let rowIcon: CGFloat = 16
    /// Rick's mark beside a pill's label, before it scales with text size.
    public static let pillMark: CGFloat = 36
    /// Rick's mark alone as the listening indicator: its height, and its width as a multiple of it, which the row of bars spreads across.
    public static let voiceMark: CGFloat = 36
    public static let voiceMarkAspect: CGFloat = 2
    /// Rick's mark in the composer's field, and in a steer or background task row.
    public static let fieldMark: CGFloat = 24
    public static let rowMark: CGFloat = 20
    /// The compact notch's handle bar.
    public static let handle = CGSize(width: 28, height: 2)
    /// The comfortable target for a primary action.
    public static let hitTarget: CGFloat = 44
    /// A connector between steps or a quote's bar.
    public static let rule: CGFloat = 2
    /// The thickness of a slider or progress track.
    public static let track: CGFloat = 4
    /// The least height a pane's full empty state takes, so it sits centered in an empty list.
    public static let emptyPane: CGFloat = 180
    /// The height of a scrolling list's faded top and bottom edge.
    public static let fadeEdge: CGFloat = 18
    /// Settings tab: its height and the width of an unselected one.
    public static let tab: CGFloat = 36
    /// Gap between a tab bar's cells, and between the bar and its pill.
    public static let tabGap: CGFloat = 2
    /// An in-content segmented picker: the height of one cell.
    public static let segment: CGFloat = 28
    /// Diameter of the problem dot on a tab icon.
    public static let dot: CGFloat = 7
    public static let switchTrack = CGSize(width: 40, height: 24)
    public static let switchInset: CGFloat = 2
    public static let editor: CGFloat = 90
    public static let editorTall: CGFloat = 135
    /// The widest an attachment's file name draws in its chip before it truncates, before it scales with text size.
    public static let chipName: CGFloat = 120
    /// The tallest a reply's thinking grows before it scrolls, before it scales with text size.
    public static let thinkingMax: CGFloat = 160
    /// The share of a Settings page's visible height a scrolling list may fill before it scrolls on its own.
    public static let listShare: CGFloat = 0.6
    /// A confirmation sheet's width: it takes its ideal unless the window is narrower or the text needs more.
    /// `sheetMin` is also the longest line a centered message runs to, so an empty state reads as a short paragraph.
    public static let sheetMin: CGFloat = 320
    public static let sheetIdeal: CGFloat = 420
    public static let sheetMax: CGFloat = 520
}

/// The notch's glass: its drop shadow, the lit rim drawn on an unfocused pill, and how the black body fades into glass.
public enum RickGlassLook {
    /// Big, soft and mostly downward, so the glass floats off the desktop.
    public static let shadowRadius: CGFloat = 24
    public static let shadowOffsetY: CGFloat = 10
    /// Clipped to the shape, so half of it shows: a 1pt inner line.
    public static let rimWidth: CGFloat = 2
    /// The body's glassy bottom edge and the top of the pill's scrim. Increased Contrast keeps text over it at 4.5:1 even on a white wallpaper.
    private static let glassEdge = Color.shade(0.32, high: 0.75)
    /// The scrim inside the glass: as thin at the top as the notch body's glassy bottom edge, so the same glass shows through,
    /// passing `rickScrim` at mid-height where the label sits, and nearly opaque at the bottom.
    public static let scrim = LinearGradient(stops: [.init(color: glassEdge, location: 0), .init(color: .rickScrim, location: 0.5),
                                                     .init(color: .black.opacity(0.88), location: 1)], startPoint: .top, endPoint: .bottom)
    /// A faint highlight over the top half.
    public static let rimSheen = Color.white.opacity(0.05)
    /// The inner stroke, lit along the top edge and gone by mid-height.
    public static let rimStops: [Gradient.Stop] = [.init(color: .white.opacity(0.24), location: 0), .init(color: .white.opacity(0.07), location: 0.2),
                                                   .init(color: .clear, location: 0.5)]
    /// Solid notch black at the camera, thinning to near clear at the bottom edge, and staying dark under Increased Contrast.
    public static let bodyFade: [Gradient.Stop] = [.init(color: .rickNotch, location: 0), .init(color: Color.shade(0.88, high: 0.92), location: 0.2),
                                                   .init(color: Color.shade(0.52, high: 0.8), location: 0.58), .init(color: glassEdge, location: 1)]
}

/// Liquid-glass geometry, in points: shapes inside one container within `mergeDistance`
/// share a neck. Separate actions rest `apartGap` apart so they only merge while one buds out of another.
public enum RickLiquid {
    public static let mergeDistance: CGFloat = 20
    public static let apartGap: CGFloat = 26
    /// How far a bubble shrinks while it sits home inside its parent.
    public static let homeScale: CGFloat = 0.72
}

// MARK: - Shared components

/// How a `rickCard` sits: a bare `row` fill for a settings row or notice, or a full-width `tile` with a hairline stroke for a card part.
public enum RickCardStyle { case row, tile }

public extension View {
    /// A padded surface for one settings row, notice or card part.
    func rickCard(_ style: RickCardStyle = .row, padding: CGFloat = RickSpacing.md, radius: CGFloat = RickRadius.card) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self.padding(padding)
            .frame(maxWidth: style == .tile ? .infinity : nil, alignment: .leading)
            .background { if style == .tile { shape.fill(Color.rickSurface).strokeBorder(Color.rickStroke, lineWidth: RickSize.hairline) } else { shape.fill(Color.rickSurface) } }
    }
}

/// The single empty/placeholder state used by every pane. Optional call to
/// action so "empty" can explain how content appears instead of shrugging.
/// `inline` is the in-section form: one wrapping line where a list or value would be.
/// Its keys look up the main bundle's strings, where the app's callers keep them.
public struct RickEmptyState: View {
    let symbol: String?
    let title: LocalizedStringKey
    var message: LocalizedStringKey?
    var actionTitle: LocalizedStringKey?
    var action: (() -> Void)?

    public init(symbol: String, title: LocalizedStringKey, message: LocalizedStringKey? = nil, actionTitle: LocalizedStringKey? = nil, action: (() -> Void)? = nil) {
        self.symbol = symbol; self.title = title; self.message = message; self.actionTitle = actionTitle; self.action = action
    }

    public init(inline text: LocalizedStringKey) {
        symbol = nil; title = text
    }

    public var body: some View {
        if let symbol { full(symbol) } else {
            Text(title).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func full(_ symbol: String) -> some View {
        VStack(spacing: RickSpacing.md) {
            Spacer()
            Image(systemName: symbol)
                .font(Font.rickIcon.weight(.light))
                .foregroundStyle(Color.rickTextTertiary)
            Text(title)
                .font(.rickRow)
                .foregroundStyle(Color.rickTextSecondary)
            if let message {
                Text(message)
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickTextTertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: RickSize.sheetMin)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.rick(.ghost, size: .bare))
                    .font(.rickRow)
                    .foregroundStyle(Color.rickLink)
                    .padding(.top, RickSpacing.hair)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The single uppercased section header used across Settings, panes and menus. `compact` is the footnote size a dense list such as the mention menu takes.
/// With `isExpanded` the title is a disclosure that opens and closes the section. Its keys look up the main bundle's strings.
public struct RickSectionHeader: View {
    public enum Size { case regular, compact }

    let title: LocalizedStringKey
    var size: Size
    var isExpanded: Binding<Bool>?
    var actionTitle: LocalizedStringKey?
    var action: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(title: LocalizedStringKey, size: Size = .regular, isExpanded: Binding<Bool>? = nil, actionTitle: LocalizedStringKey? = nil, action: (() -> Void)? = nil) {
        self.title = title; self.size = size; self.isExpanded = isExpanded; self.actionTitle = actionTitle; self.action = action
    }

    private var label: some View {
        Text(title)
            .textCase(.uppercase)
            .font((size == .compact ? Font.rickFootnote : .rickCaption).weight(.semibold))
            .foregroundStyle(Color.rickTextTertiary)
            .tracking(0.5)
    }

    public var body: some View {
        HStack(spacing: RickSpacing.xs) {
            if let isExpanded {
                Button { withAnimation(RickMotion.animation(.reveal, reduceMotion: reduceMotion)) { isExpanded.wrappedValue.toggle() } } label: {
                    HStack(spacing: RickSpacing.xs) { label; RickChevron(open: isExpanded.wrappedValue) }.contentShape(Rectangle())
                }
                .buttonStyle(.rick(.ghost, size: .bare))
                .accessibilityAddTraits(.isHeader)
                .accessibilityValue(isExpanded.wrappedValue ? Text("Expanded") : Text("Collapsed"))
            } else {
                label.accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.rick(.ghost, size: .bare))
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickLink)
            }
        }
    }
}

/// The one disclosure glyph: a chevron that points along the reading direction while closed and turns down while open.
public struct RickChevron: View {
    let open: Bool
    @Environment(\.layoutDirection) private var direction

    public init(open: Bool) { self.open = open }

    public var body: some View {
        Image(systemName: "chevron.forward")
            .font(.rickGlyph)
            .foregroundStyle(Color.rickTextTertiary)
            .rotationEffect(.degrees(open ? (direction == .rightToLeft ? -90 : 90) : 0))
            .accessibilityHidden(true)
    }
}

/// The one close, dismiss or remove x: a `closeButton` box, on a surface when `filled`, that takes the color around it.
/// It draws at its own size and, like every Rick button, takes a `minHit` pointer target.
public struct RickCloseButton: View {
    let label: Text
    var filled = false
    let action: @MainActor () -> Void

    public init(_ label: Text, filled: Bool = false, action: @escaping @MainActor () -> Void) {
        self.label = label; self.filled = filled; self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.rickClose)
                .frame(width: RickSize.closeButton, height: RickSize.closeButton)
                .background { if filled { Circle().fill(Color.rickSurface) } }
        }
        .buttonStyle(.rick(.ghost, size: .bare))
        .accessibilityLabel(label)
    }
}

public extension View {
    /// Grows the pointer target on each axis to at least `minHit`, and toward `side` (`hitTarget` for a primary action), centered, without changing the layout or the drawing.
    /// The whole frame takes clicks, and a clear backing overhangs it: SwiftUI hit-tests a child's own frame where it overhangs its parent, while a content shape
    /// drawn past a view's frame is undocumented. Past `minHit` the backing reaches at most half the `sm` gap Rick leaves between controls, so neighbors' targets meet and never cross.
    func rickHitTarget(_ side: CGFloat = RickSize.minHit) -> some View {
        contentShape(.interaction, Rectangle()).background {
            Color.clear.contentShape(.interaction, Rectangle())
                .frame(minWidth: RickSize.minHit, minHeight: RickSize.minHit)
                .frame(maxWidth: side, maxHeight: side)
                .padding(-RickSpacing.sm / 2)
        }
    }
}
