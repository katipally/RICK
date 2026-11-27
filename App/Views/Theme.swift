import AppKit
import RCore
// Every app file sees the design tokens through this one import.
@_exported import RDesign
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
    /// The least height of a notch drawn into a menu bar strip, tall enough for the open panel's tabs.
    static let minClosedHeight: CGFloat = 30
    /// A notch measured from the menu bar's two halves is this much wider than the gap, so it covers the camera housing's rounded edges.
    static let notchOverlap: CGFloat = 4

    /// Open panel sizes: a share of the display, clamped so a small display still gets a usable panel and a large one does not stretch it.
    enum Panel {
        /// The width share every tab takes, which the live chat grows to at most.
        static let widthShare: CGFloat = 0.4
        static let homeMinWidth: CGFloat = 480
        static let chatsWidth: ClosedRange<CGFloat> = 540...680
        static let chatsHeightShare: CGFloat = 0.42
        static let chatsHeight: ClosedRange<CGFloat> = 300...480
        static let paneWidth: ClosedRange<CGFloat> = 560...700
        static let paneHeightShare: CGFloat = 0.48
        static let paneHeight: ClosedRange<CGFloat> = 380...560
        /// Setup reads like a page, so it stands taller than a tab.
        static let onboardingWidth: ClosedRange<CGFloat> = 520...680
        static let onboardingHeightShare: CGFloat = 0.62
        static let onboardingHeight: ClosedRange<CGFloat> = 420...640
        /// Room the live chat adds under its transcript's own height.
        static let homeBodyPad: CGFloat = 24
        /// How far past the panel the pointer still counts as on it: generous while leaving, so the grace starts only on a clear move away.
        static let closeZoneInset = CGSize(width: 48, height: 44)
        /// Tighter for a click, which only needs to be clearly off the panel; also how far the pointer must leave a closed notch before hover may reopen it.
        static let clickZoneInset: CGFloat = 8
    }
}

extension WidgetNode.Tone {
    var color: Color { rick.color }

    private var rick: RickTone {
        switch self {
        case .neutral: .neutral
        case .success: .success
        case .warning: .warning
        case .error: .error
        case .accent: .accent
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
