import AppKit
import RCore
import SwiftUI

/// Single source of truth for the notch's fixed geometry constants. Every
/// camera-reserve gap, size delta, and corner radius routes through here so the
/// closed "bars" and the open header stay pixel-aligned, a hard requirement for
/// the matched-geometry morph, where a mismatched reserve makes content jump.
enum NotchMetrics {
    /// Notch size on displays without a physical notch.
    static let fallbackClosedSize = CGSize(width: 185, height: 32)
    /// Central void reserved for the camera in the open tab header.
    static let headerCameraReserve: CGFloat = 8
    /// Slack around the content inside the fixed window, enough for the glass shadow's radius plus its drop.
    static let shadowPadding: CGFloat = 40
    /// The floating glass tray (composer / Back-to-latest / Stop / Continue)
    /// lives BELOW the black body: this is the gap between the notch's bottom
    /// edge and the tray, and the tray's own height. The window reserves both so
    /// a max-height answer plus the tray still fits inside the fixed panel.
    static let trayGap: CGFloat = 10
    /// Hit-region + reserve height for the tray. The composer's row is one
    /// button tall; a taller capsule grows downward and reports its height.
    static let trayHeight: CGFloat = composerButton + 48
    /// Tallest the attach sheet grows, from the [+] button's top edge, before its content scrolls. The window reserves it, down to the display's visible bottom.
    static let attachSheetMaxHeight: CGFloat = 360
    /// Tallest the `@` list grows under the composer before it scrolls; the canvas caps it lower when the display is short.
    static let mentionMaxHeight: CGFloat = 240
    /// Total width the closed notch grows by while hovered, in points.
    static let hoverLift: CGFloat = 4
    /// Corner radii: (top, bottom) for the closed notch and the open panel.
    static let cornerClosed: (top: CGFloat, bottom: CGFloat) = (6, 14)
    static let cornerOpen: (top: CGFloat, bottom: CGFloat) = (20, 26)
    /// Radius of a scrolling surface's clip: the open panel's bottom radius less how far the content sits inside the panel's straight side.
    static let scrollRadius = cornerOpen.bottom - (bodyInset - cornerOpen.top)
    /// The least height of a status pill.
    static let pillHeight: CGFloat = 44
    /// The composer's one-line height, which its circular buttons share, so the row reads a step taller than the pill it morphs into.
    static let composerButton = (pillHeight * 1.1).rounded()
    /// The pill's corner radius: a capsule at the composer's one-line height and any shorter pill, a rounded rectangle once a draft or card is taller.
    static let composerRadius = composerButton / 2
    /// The corner radius of a card pill, which stays a rounded rectangle at its taller height.
    static let cardRadius = pillHeight / 2
    /// The glyph in a composer button, a little over a third of its height.
    static let composerGlyph = (composerButton * 0.36).rounded()
    /// Between a leading mark and the text after it, as a share of the pill's height.
    static let markGap: CGFloat = 0.3
    /// Between the pill and each button.
    static let composerGap = RickSpacing.xs
    /// The composer's glass container spacing at rest. Glass fuses gaps up to about half of it, so the `composerGap` (6) stays apart.
    static let composerRestSpacing: CGFloat = 8
    /// How far below the closed notch the detached composer rests.
    static let dropGap: CGFloat = 28
    /// Body text wraps at 36 em of the body size, a comfortable line length however wide the panel grows.
    static let readingWidth: CGFloat = 36 * NSFont.rickBody.pointSize
    /// Inset of the open panel's content from its left and right edges.
    static let bodyInset: CGFloat = 34
    /// Comfortable height of Home's body while there is no conversation, the greeting.
    static let greetingHeight: CGFloat = 190
}

extension NSColor {
    /// One role, two values: resolves against the appearance it is drawn in.
    static func rick(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.name {
            case .darkAqua: dark
            case .aqua: light
            default: appearance.bestMatch(from: themes) == .darkAqua ? dark : light
            }
        }
    }
    private static let themes: [NSAppearance.Name] = [.darkAqua, .aqua]
}

private extension Color {
    static func role(light: NSColor, dark: NSColor) -> Color { Color(nsColor: .rick(light: light, dark: dark)) }

    /// Ink that reads on the surface behind it: white at `dark` in Dark, black at `light` in Light.
    static func ink(dark: CGFloat, light: CGFloat) -> Color { role(light: NSColor(white: 0, alpha: light), dark: NSColor(white: 1, alpha: dark)) }
}

private extension NSColor {
    static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
}

/// Semantic palette: every color in the app is a role below, each with a Light and a Dark value. The notch panel forces Dark
/// because it extends the black hardware notch; the roles still resolve, so a view hosted anywhere else follows the system appearance.
extension Color {
    // Status
    static let rickError = Color.role(light: .rgb(0.78, 0.12, 0.12), dark: .rgb(1.0, 0.45, 0.45))
    static let rickSuccess = Color.role(light: .rgb(0.06, 0.45, 0.20), dark: .rgb(0.4, 0.85, 0.5))
    static let rickWarning = Color.role(light: .rgb(0.62, 0.36, 0.0), dark: .rgb(1.0, 0.75, 0.3))
    static let rickAccent = Color(nsColor: .controlAccentColor)
    static let rickLink = Color(nsColor: .controlAccentColor)
    /// Content on an accent, status or other saturated fill.
    static let rickOnAccent = Color.white

    // Surfaces. Each step is a little brighter (Dark) or darker (Light) than the one behind it.
    /// Card / pill / row fill, bright enough to separate from the black body.
    static let rickSurface = Color.ink(dark: 0.08, light: 0.05)
    static let rickSurfaceHover = Color.ink(dark: 0.13, light: 0.08)
    /// Raised surface: user bubbles, selected states, the pressed or on end of a control.
    static let rickSurfaceActive = Color.ink(dark: 0.15, light: 0.11)
    /// A recess in a surface: code and detail wells, task rows.
    static let rickWell = Color.role(light: NSColor(white: 0, alpha: 0.06), dark: NSColor(white: 0, alpha: 0.3))
    /// Hairline stroke that keeps surfaces from dissolving into the background.
    static let rickStroke = Color.ink(dark: 0.10, light: 0.12)
    /// Solid stand-ins for the notch body and for glass when Reduce Transparency is on.
    static let rickSolid = Color.role(light: NSColor(white: 0.96, alpha: 1), dark: NSColor(white: 0.075, alpha: 1))
    static let rickSolidRaised = Color.role(light: NSColor(white: 1, alpha: 1), dark: NSColor(white: 0.15, alpha: 1))

    // Overlays, the same in both appearances: the glass sits over arbitrary wallpaper, so it needs the same dimming either way.
    /// Dims the backdrop under glass so light content keeps 4.5:1 over a white wallpaper, where glass alone reads mid gray.
    static let rickScrim = Color.black.opacity(0.55)
    /// The physical notch.
    static let rickNotch = Color.black
    /// Nearly clear but not zero: WindowServer only routes events to pixels with some alpha.
    static let rickHit = Color.black.opacity(0.02)
    static let rickShadow = Color.black.opacity(0.4)

    // Text. Tertiary holds 4.5:1 on a raised surface over lit glass; the others clear it by more.
    /// Body text and titles.
    static let rickTextPrimary = Color.ink(dark: 0.92, light: 0.88)
    /// Supporting text: metadata, subtitles, row detail.
    static let rickTextSecondary = Color.ink(dark: 0.74, light: 0.66)
    /// De-emphasized text: timestamps, placeholders, empty states.
    static let rickTextTertiary = Color.ink(dark: 0.66, light: 0.58)
    /// A person's avatar fill, from a hue of 0 to 1 derived from their name. Dark enough for `rickOnAccent` text.
    static func rickIdentity(hue: Double) -> Color { Color(hue: hue, saturation: 0.5, brightness: 0.5) }
    /// Inline code.
    static let rickCodeText = Color.role(light: .rgb(0.10, 0.25, 0.55), dark: .rgb(0.85, 0.9, 1.0))
}

extension WidgetNode.Tone {
    var color: Color {
        switch self {
        case .neutral: .rickTextSecondary
        case .success: .rickSuccess
        case .warning: .rickWarning
        case .error: .rickError
        case .accent: .rickAccent
        }
    }
}

extension WidgetNode.Status {
    var tone: WidgetNode.Tone {
        switch self {
        case .pending: .neutral
        case .current: .accent
        case .complete: .success
        case .failed: .error
        }
    }
}

/// Type scale: each role is a system text style plus a weight, so it follows the system text size where macOS supports it.
/// On macOS a style's default size is fixed (body 13, callout 12, subheadline 11, footnote 10), and none of these goes below footnote.
extension Font {
    static let rickTitle = Font.system(.title3, weight: .semibold)
    static let rickBody = Font.system(.body)
    static let rickRow = Font.system(.callout, weight: .medium)
    /// A pill's status text, about a third of the pill's height.
    static let rickStatus = Font.system(.title2)
    /// What you type in the composer, about a third of its height.
    static let rickInput = Font.system(.title3)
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

extension NSFont {
    /// `rickBody` for the AppKit text view that must match it, scaled with the same text size.
    static var rickBody: NSFont { .preferredFont(forTextStyle: .body) }
    /// `rickCaption` for the AppKit field that must match it.
    static var rickCaption: NSFont { .preferredFont(forTextStyle: .subheadline) }
    /// `rickInput` for the composer's text view.
    static var rickInput: NSFont { .preferredFont(forTextStyle: .title3) }
}

/// Corner-radius scale. Three steps: controls (badges, pills, small buttons),
/// cards (rows, surfaces), panels (composer, large containers). `chip` and `inset`
/// bracket `control` for tiny tags and padded settings rows; `attach` is the
/// attachment card; `pill` exceeds any height so a rounded rectangle reads as a capsule.
enum RickRadius {
    static let chip: CGFloat = 6
    static let control: CGFloat = 8
    static let inset: CGFloat = 10
    static let card: CGFloat = 12
    static let panel: CGFloat = 20
    static let attach: CGFloat = 26
    static let pill: CGFloat = 100
}

/// Opacity steps for state and tint, so identical meanings fade by identical amounts.
enum RickOpacity {
    /// Anything that cannot be used right now.
    static let disabled = 0.4
    /// Present but set back: a struck item, an unselected series, a pending step.
    static let dimmed = 0.55
    /// A pressed control under Reduce Motion, where it dims instead of shrinking.
    static let pressed = 0.6
    /// A tint's quiet fill behind a notice or row.
    static let wash = 0.12
    /// A tint's selected or hovered fill.
    static let tint = 0.2
    /// A tint's border, and a progress fill.
    static let edge = 0.4
    /// A tint's outline.
    static let outline = 0.7
}

/// Spacing scale for padding and stack gaps.
enum RickSpacing {
    static let hair: CGFloat = 2
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 6
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 24
}

/// Fixed control geometry, in points, for Settings.
enum RickSize {
    /// Stroke of a card or control outline.
    static let hairline: CGFloat = 1
    /// A notch header tab: its icon box.
    static let notchTab = CGSize(width: 30, height: 26)
    /// A small round icon button, like a close or remove x, and a row action's icon button.
    static let iconButton: CGFloat = 20
    static let iconAction: CGFloat = 24
    /// The icon column of a list row.
    static let rowIcon: CGFloat = 16
    /// Rick's mark beside a pill's label, before it scales with text size.
    static let pillMark: CGFloat = 36
    /// Rick's mark alone as the listening indicator: its height, and its width as a multiple of it, which the row of bars spreads across.
    static let voiceMark: CGFloat = 36
    static let voiceMarkAspect: CGFloat = 2
    /// Rick's mark in the composer's field, and in a steer or background task row.
    static let fieldMark: CGFloat = 24
    static let rowMark: CGFloat = 20
    /// The compact notch's handle bar.
    static let handle = CGSize(width: 28, height: 2)
    /// The smallest comfortable pointer target.
    static let hitTarget: CGFloat = 44
    /// The height of a scrolling list's faded top and bottom edge.
    static let fadeEdge: CGFloat = 18
    /// Settings tab: its height and the width of an unselected one.
    static let tab: CGFloat = 36
    /// Gap between a tab bar's cells, and between the bar and its pill.
    static let tabGap: CGFloat = 2
    /// An in-content segmented picker: the height of one cell.
    static let segment: CGFloat = 28
    /// Diameter of the problem dot on a tab icon.
    static let dot: CGFloat = 7
    static let switchTrack = CGSize(width: 40, height: 24)
    static let switchInset: CGFloat = 2
    static let editor: CGFloat = 90
    static let editorTall: CGFloat = 135
    /// The share of a Settings page's visible height a scrolling list may fill before it scrolls on its own.
    static let listShare: CGFloat = 0.6
    /// A confirmation sheet's width: it takes its ideal unless the window is narrower or the text needs more.
    static let sheetMin: CGFloat = 320
    static let sheetIdeal: CGFloat = 420
    static let sheetMax: CGFloat = 520
}

/// The notch's glass: its drop shadow, the lit rim drawn on an unfocused pill, and how the black body fades into glass.
enum RickGlassLook {
    /// Big, soft and mostly downward, so the glass floats off the desktop.
    static let shadowRadius: CGFloat = 24
    static let shadowOffsetY: CGFloat = 10
    /// Clipped to the shape, so half of it shows: a 1pt inner line.
    static let rimWidth: CGFloat = 2
    /// The scrim inside the glass: as thin at the top as the notch body's glassy bottom edge, so the same glass shows through,
    /// passing `rickScrim` at mid-height where the label sits, and nearly opaque at the bottom.
    static let scrim = LinearGradient(stops: [.init(color: Color.rickNotch.opacity(0.12), location: 0), .init(color: .rickScrim, location: 0.5),
                                              .init(color: .black.opacity(0.88), location: 1)], startPoint: .top, endPoint: .bottom)
    /// A faint highlight over the top half.
    static let rimSheen = Color.white.opacity(0.05)
    /// The inner stroke, lit along the top edge and gone by mid-height.
    static let rimStops: [Gradient.Stop] = [.init(color: .white.opacity(0.24), location: 0), .init(color: .white.opacity(0.07), location: 0.2),
                                            .init(color: .clear, location: 0.5)]
    /// Solid notch black at the camera, thinning to near clear at the bottom edge.
    static let bodyFade: [Gradient.Stop] = [.init(color: .rickNotch, location: 0), .init(color: Color.rickNotch.opacity(0.88), location: 0.2),
                                            .init(color: Color.rickNotch.opacity(0.52), location: 0.58), .init(color: Color.rickNotch.opacity(0.12), location: 1)]
}

/// Liquid-glass geometry, in points: shapes inside one container within `mergeDistance`
/// share a neck. Separate actions rest `apartGap` apart so they only merge while one buds out of another.
enum RickLiquid {
    static let mergeDistance: CGFloat = 20
    static let apartGap: CGFloat = 26
    /// How far a bubble shrinks while it sits home inside its parent.
    static let homeScale: CGFloat = 0.72
}

// MARK: - Shared components

/// How a `rickCard` sits: a bare `row` fill for a settings row or notice, or a full-width `tile` with a hairline stroke for a card part.
enum RickCardStyle { case row, tile }

extension View {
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
struct RickEmptyState: View {
    let symbol: String
    let title: LocalizedStringKey
    var message: LocalizedStringKey? = nil
    var actionTitle: LocalizedStringKey? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 10) {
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
                    .frame(maxWidth: 320)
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

/// The single uppercased section header used across Settings and panes.
struct RickSectionHeader: View {
    let title: LocalizedStringKey
    var actionTitle: LocalizedStringKey? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack {
            Text(title)
                .textCase(.uppercase)
                .font(.rickCaption.weight(.semibold))
                .foregroundStyle(Color.rickTextTertiary)
                .tracking(0.5)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.rick(.ghost, size: .bare))
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickLink)
            }
        }
    }
}
