import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The attach card's own state. Picks wait here until Add, so closing the card for any reason discards them.
@MainActor @Observable
final class AttachCard {
    /// How long the card keeps drawing after it closes, so its shrink can finish: the pill clock's length.
    static let settleTime = Duration.seconds(RickMotion.Pill.total)

    private(set) var isOpen = false
    /// Open, plus the shrink after it closes.
    private(set) var isMounted = false
    /// The last close was Add, which shrinks the card home without the open morph's bounce.
    private(set) var added = false
    private(set) var picks: [Attachment] = []
    private(set) var error: String?
    /// The file picker is up; the notch must not close under it.
    private(set) var isPicking = false
    @ObservationIgnored private var settling: Task<Void, Never>?
    /// The panel the card lives in, which takes the keyboard back when the picker closes.
    @ObservationIgnored weak var host: NSWindow?
    /// How much of a document one pick may carry, set by whoever opens the card.
    @ObservationIgnored private var characters = MentionCategories.characters(contextTokens: nil)

    var canAdd: Bool { !picks.isEmpty }

    func open(characters: Int = MentionCategories.characters(contextTokens: nil)) {
        self.characters = characters
        settling?.cancel()
        (isOpen, isMounted, added) = (true, true, false)
    }

    func close() {
        guard isOpen else { return }
        (isOpen, picks, error) = (false, [], nil)
        settling = Task {
            try? await Task.sleep(for: Self.settleTime)
            if !Task.isCancelled { isMounted = false }
        }
    }

    func commit(into chat: ChatStore) {
        picks.forEach(chat.addAttachment)
        close()
        added = true
    }

    func remove(_ id: String) { picks.removeAll { $0.id == id } }

    /// The one loader path for the picker and for drops on the card.
    func take(_ urls: [URL]) async {
        guard isOpen else { return }
        var failed: [String] = []
        for url in urls {
            let attachment = await AttachmentLoader.loadOffMain(url: url, characters: characters)
            guard isOpen else { return }
            if let attachment { picks.append(attachment) } else { failed.append(url.lastPathComponent) }
        }
        error = failed.isEmpty ? nil : "Couldn’t read \(failed.formatted()). Attach an image, a document or a text file."
    }

    func choose() {
        guard isOpen, !isPicking else { return }
        isPicking = true
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .text, .sourceCode, .json, .pdf, .rtf] + ["docx", "xlsx", "pptx", "doc", "odt"].compactMap { UTType(filenameExtension: $0) }
        panel.begin { [weak self] result in
            Task { @MainActor in
                self?.isPicking = false
                if let host = self?.host, host.canBecomeKey { host.makeKey() }
                if result == .OK { await self?.take(panel.urls) }
            }
        }
    }
}

/// What the canvas leaves around the composer, in points.
struct AttachRoom {
    /// From the composer's top edge down to the canvas bottom, less the shadow margin.
    var below: CGFloat = 0
    /// From the composer's right edge to the canvas edge, less the shadow margin.
    var beside: CGFloat = 0
}

/// The [+] button's glass, grown into a sheet: while the card is mounted this view is one rounded rectangle that starts as
/// the button's circle and, with its top-left corner pinned, stretches right across the composer row and down, and back on
/// close. An Add bubble buds from the sheet's corner once there is something to add. It draws in its own glass container
/// so it never fuses with the composer's glass.
struct AttachCardView: View {
    let card: AttachCard
    let chat: ChatStore
    let room: AttachRoom
    /// The composer's width, which the sheet spans.
    let width: CGFloat
    /// The composer's height. The sheet's top-left corner is the [+] button's, one button above the row's bottom edge.
    let rowHeight: CGFloat

    @State private var expanded = false
    @State private var revealed = false
    @State private var contentHeight: CGFloat = 0
    @State private var bubbleDrawn = false
    @State private var budded = false
    @State private var bubbleWidth: CGFloat = 0
    @State private var targeted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let bubbleHeight: CGFloat = 48
    private static let bubblePadding: CGFloat = 22

    /// Tallest the sheet may be: its preferred maximum, or what the canvas leaves under the button's top edge (and the bubble, when it sits below).
    static func maxHeight(room: CGFloat, rowHeight: CGFloat, bubbleBelow: Bool) -> CGFloat {
        let left = room - (rowHeight - NotchMetrics.composerButton) - (bubbleBelow ? bubbleHeight + RickLiquid.apartGap : 0)
        return max(0, min(NotchMetrics.attachSheetMaxHeight, left))
    }

    /// Outward from the corner when the canvas has room, else below it.
    private var beside: Bool { RickLiquid.apartGap + bubbleWidth <= room.beside }
    private var maxHeight: CGFloat { Self.maxHeight(room: room.below, rowHeight: rowHeight, bubbleBelow: !beside) }
    private var full: Bool { expanded || reduceMotion }
    /// The sheet's shape rides the pill clock: it moves from `fadeOut` on, and fades to a cross-fade under Reduce Motion.
    private var shapeClock: Animation { reduceMotion ? RickMotion.Pill.reduced : RickMotion.Pill.shape }
    private var shownWidth: CGFloat { full ? width : NotchMetrics.composerButton }
    private var shownHeight: CGFloat { full ? min(contentHeight, maxHeight) : NotchMetrics.composerButton }
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: full ? RickRadius.attach : NotchMetrics.composerButton / 2, style: .continuous)
    }

    var body: some View {
        sheet
            // Zero tall and top-anchored one button above the row's bottom edge: the button's top-left, which never moves.
            .frame(height: 0, alignment: .top)
            .offset(y: -NotchMetrics.composerButton)
            // Measured while collapsed, so the sheet knows its full height on the frame it starts to grow.
            .background(alignment: .topLeading) {
                content.fixedSize(horizontal: false, vertical: true).hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .task(id: card.isOpen) {
                if card.isOpen {
                    guard (try? await Task.sleep(for: RickMotion.Dictation.mountFrame)) != nil else { return } // one frame to draw collapsed
                    withAnimation(shapeClock) { expanded = true }
                    withAnimation(reduceMotion ? RickMotion.Pill.reduced : RickMotion.Pill.reveal) { revealed = true }
                } else {
                    withAnimation(reduceMotion ? RickMotion.Pill.reduced : RickMotion.Pill.fadeOutAnimation) { revealed = false }
                    withAnimation(shapeClock) { expanded = false }
                }
            }
            // A closing sheet lets taps through to the [+] button beneath it.
            .allowsHitTesting(card.isOpen)
            .task(id: card.canAdd) {
                if card.canAdd {
                    bubbleDrawn = true
                    guard (try? await Task.sleep(for: .milliseconds(30))) != nil else { return }
                    withAnimation(reduceMotion ? RickMotion.Pill.reduced : RickMotion.Pill.spring) { budded = true }
                } else {
                    withAnimation(reduceMotion ? RickMotion.Pill.reduced : RickMotion.Pill.spring) { budded = false }
                    guard (try? await Task.sleep(for: AttachCard.settleTime)) != nil else { return }
                    bubbleDrawn = false
                }
            }
    }

    // MARK: - Sheet

    private var sheet: some View {
        GlassEffectContainer(spacing: RickLiquid.mergeDistance) { shapeAndBubble }
    }

    private var shapeAndBubble: some View {
        ScrollView {
            content
                .blur(radius: revealed || reduceMotion ? 0 : 6)
                .opacity(revealed ? 1 : 0)
                .allowsHitTesting(revealed)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: shownWidth, height: shownHeight, alignment: .topLeading)
        .clipShape(shape)
        .overlay(alignment: .topLeading) {
            Image(systemName: "plus")
                .font(.rickBody.weight(.semibold))
                .frame(width: NotchMetrics.composerButton, height: NotchMetrics.composerButton)
                .opacity(full ? 0 : 1)
        }
        .rickGlass(shape)
        .opacity(reduceMotion && !expanded ? 0 : 1)
        .rickAnimation(RickMotion.Pill.spring, value: min(contentHeight, maxHeight))
        .overlay(alignment: .bottomTrailing) { addBubble }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Attach files")
    }

    private var content: some View {
        VStack(spacing: RickSpacing.md) {
            HStack {
                Text("Attach files").font(.rickRow).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
                Spacer(minLength: 0)
                Button { card.close() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.rickTextSecondary)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.rickSurface))
                        .contentShape(Circle())
                }
                .buttonStyle(RickPressStyle())
                .help("Close (Esc)")
                .accessibilityLabel("Close attach card")
            }
            VStack(spacing: RickSpacing.sm) {
                Image(systemName: "arrow.down.doc").font(.rickTitle)
                Text("Drop files or images").font(.rickRow)
                Button { card.choose() } label: {
                    Text("Choose files")
                        .font(.rickRow)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, RickSpacing.md).padding(.vertical, RickSpacing.xs)
                        .background(Capsule().fill(Color.rickSurfaceActive))
                        .contentShape(Capsule())
                }
                .buttonStyle(RickPressStyle())
            }
            .foregroundStyle(Color.rickTextSecondary)
            .frame(maxWidth: .infinity)
            .padding(RickSpacing.lg)
            .overlay {
                RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
                    .strokeBorder(targeted ? Color.rickTextPrimary : Color.rickTextTertiary, style: StrokeStyle(lineWidth: 1.5, dash: [5]))
            }
            .contentShape(Rectangle())
            .dropDestination(for: URL.self) { urls, _ in
                Task { await card.take(urls) }
                return !urls.isEmpty
            } isTargeted: { targeted = $0 }
            .rickAnimation(RickMotion.micro, value: targeted)
            Text("Images up to 20 MB. PDF, Office and text files are read as text.")
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextTertiary)
            if !card.picks.isEmpty {
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    ForEach(card.picks) { pick in
                        AttachmentChip(attachment: pick) { card.remove(pick.id) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = card.error {
                Text(error)
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickError)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(RickSpacing.lg)
        .frame(width: width)
        .rickAnimation(RickMotion.Pill.spring, value: card.picks.map(\.id))
        .rickAnimation(RickMotion.content, value: card.error)
    }

    // MARK: - Add bubble

    @ViewBuilder private var addBubble: some View { if bubbleDrawn { bubble } }

    /// Rests `apartGap` outside the sheet's corner and buds out of it, shrinking home inside the corner.
    private var bubble: some View {
        let away = budded || reduceMotion
        let home = (1 - RickLiquid.homeScale) / 2
        let out = beside ? CGSize(width: RickLiquid.apartGap + bubbleWidth, height: 0) : CGSize(width: 0, height: RickLiquid.apartGap + Self.bubbleHeight)
        let offset = away ? out : CGSize(width: -bubbleWidth * home, height: -Self.bubbleHeight * home)
        return Button { card.commit(into: chat) } label: {
            Text("Add")
                .font(.rickBody.weight(.semibold))
                .foregroundStyle(.primary)
                .blur(radius: budded || reduceMotion ? 0 : 6)
                .opacity(budded ? 1 : 0)
                .rickAnimation(budded ? RickMotion.Pill.reveal : RickMotion.Pill.fadeOutAnimation, value: budded)
                .padding(.horizontal, Self.bubblePadding)
                .frame(height: Self.bubbleHeight)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { bubbleWidth = $0 }
                .rickGlass(Capsule(), tint: .rickAccent, interactive: true)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!budded)
        .opacity(bubbleDrawn && (budded || !reduceMotion) ? 1 : 0)
        .rickLiquidScale(away ? 1 : card.isOpen ? RickLiquid.homeScale : 0.01)
        .offset(offset)
        .accessibilityLabel("Add to message")
    }
}
