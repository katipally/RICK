import ImageIO
import RDesign
import SwiftUI

// MARK: Drawing layer

/// Everything that is only drawn: ink. It sits in a window that ignores the mouse.
struct BoardCanvasView: View {
    let model: BoardCanvasModel

    var body: some View {
        let origin = model.origin
        let area = CGRect(origin: origin, size: model.size)
        let room = model.visible.isEmpty ? area : model.visible
        let origins = BoardGeometry.textOrigins(for: model.shapes, sizes: model.textSizes, in: room)
        ZStack(alignment: .topLeading) {
            ForEach(model.shapes) { shape in
                BoardInkView(shape: shape, width: BoardGeometry.strokeWidth(on: model.size), fontSize: BoardGeometry.fontSize(on: model.size), area: room, textOrigin: origins[shape.id],
                             measured: { if model.textSizes[shape.id] != $0 { model.textSizes[shape.id] = $0 } })
            }
        }
        .offset(x: -origin.x, y: -origin.y)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

private extension BoardColor {
    var ink: Color {
        switch self {
        case .red: RickInk.red
        case .orange: RickInk.orange
        case .yellow: RickInk.yellow
        case .green: RickInk.green
        case .blue: RickInk.blue
        case .purple: RickInk.purple
        }
    }
}

/// How ink draws on, on the `RickMotion.DrawOn` clock.
enum BoardDrawOn {
    /// 1 when a phase has been reached, and always 1 with Reduce Motion, so ink shows fully drawn from its first frame.
    static func progress(reached: Bool, reduceMotion: Bool) -> Double { reached || reduceMotion ? 1 : 0 }
}

/// One piece of ink in global points; the canvas shifts the whole stack to its display. Strokes carry a thin `RickInk.halo` outline and text a soft
/// halo, so ink reads on any background.
private struct BoardInkView: View {
    let shape: BoardShape
    let width: CGFloat
    let fontSize: CGFloat
    let area: CGRect
    /// Where the text goes clear of the other text, once it is measured.
    let textOrigin: CGPoint?
    let measured: (CGSize) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var textSize = CGSize.zero
    /// Per piece of ink, not per position, so ink that moves to follow its element keeps what it has drawn.
    @State private var stroked = false
    @State private var settled = false

    /// Half the head's width as a share of its length, and the head's length in stroke widths.
    private static let headSpread: CGFloat = 0.55, headWidths: CGFloat = 4
    private static let cornerWidths: CGFloat = 2

    var body: some View {
        let color = shape.color.ink
        let stroke = BoardDrawOn.progress(reached: stroked, reduceMotion: reduceMotion)
        let fade = BoardDrawOn.progress(reached: settled, reduceMotion: reduceMotion)
        ZStack(alignment: .topLeading) {
            if let path {
                let ink = BoardInkPath(path: path)
                // A round cap draws a dot even on a zero-length trim, so the strokes stay hidden until the draw-on starts.
                let drawn = ink.trim(from: 0, to: stroke)
                drawn.stroke(RickInk.halo, style: StrokeStyle(lineWidth: width + max(2, width * 0.6), lineCap: .round, lineJoin: .round)).opacity(stroke > 0 ? 1 : 0)
                drawn.stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)).opacity(stroke > 0 ? 1 : 0)
                if case .arrow = shape.form { ink.fill(color).opacity(fade) }
            }
            if let text = shape.text {
                let origin = textOrigin ?? BoardGeometry.textOrigin(of: textSize, for: shape.form, in: area)
                BoardWrap(width: area.width * BoardGeometry.inkTextShare) {
                    Text(text)
                        .font(.system(size: fontSize, weight: .bold, design: .rounded))
                        .foregroundStyle(color)
                        .shadow(color: RickInk.halo, radius: 1)
                        .shadow(color: RickInk.halo, radius: 3)
                        .multilineTextAlignment(.center)
                }
                .onGeometryChange(for: CGSize.self, of: \.size) { textSize = $0; measured($0) }
                .opacity(textSize == .zero ? 0 : fade)
                .position(x: origin.x + textSize.width / 2, y: origin.y + textSize.height / 2)
            }
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : RickMotion.DrawOn.stroke) { stroked = true }
            withAnimation(reduceMotion ? nil : RickMotion.DrawOn.settle) { settled = true }
        }
    }

    private var path: Path? {
        switch shape.form {
        case .arrow(let tail, let tip): arrow(tail: tail, tip: tip)
        case .box(let rect): Path(roundedRect: rect, cornerRadius: min(width * Self.cornerWidths, min(rect.width, rect.height) / 2))
        case .circle(let rect): Path(ellipseIn: rect)
        case .line(let start, let end): Path { $0.move(to: start); $0.addLine(to: end) }
        case .freehand(let points): Self.smoothed(points)
        case .label: nil
        }
    }

    private func arrow(tail: CGPoint, tip: CGPoint) -> Path {
        let dx = tip.x - tail.x, dy = tip.y - tail.y
        let length = hypot(dx, dy)
        guard length > 0 else { return Path() }
        let ux = dx / length, uy = dy / length
        let head = min(width * Self.headWidths, length * 0.6)
        let base = CGPoint(x: tip.x - ux * head, y: tip.y - uy * head)
        let wing = head * Self.headSpread
        var path = Path()
        path.move(to: tail)
        path.addLine(to: base)
        path.move(to: tip)
        path.addLine(to: CGPoint(x: base.x - uy * wing, y: base.y + ux * wing))
        path.addLine(to: CGPoint(x: base.x + uy * wing, y: base.y - ux * wing))
        path.closeSubpath()
        return path
    }

    /// Quadratic curves between segment midpoints, so a jittery polyline reads as one stroke; the ends stay exactly where they were given.
    private static func smoothed(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first, let last = points.last else { return path }
        path.move(to: first)
        for index in 1..<max(1, points.count - 1) {
            let (a, b) = (points[index], points[index + 1])
            path.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
        }
        path.addLine(to: last)
        return path
    }
}

/// Sizes its one child to the text itself, wrapped at `width`; a frame with a maximum width would take the whole maximum even for a short word.
private struct BoardWrap: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(ProposedViewSize(width: min(width, proposal.width ?? width), height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

private struct BoardInkPath: Shape {
    let path: Path
    func path(in _: CGRect) -> Path { path }
}

// MARK: Clear pill

/// The one control for a display's ink: removes it all. A small glass pill in the notch's look that reports its fitted size so the window follows it.
struct BoardClearPill: View {
    let onSize: @MainActor (CGSize) -> Void
    let onClear: @MainActor () -> Void

    @State private var fitted = CGSize.zero

    var body: some View {
        let hint = String(localized: "Clear ink", bundle: .module, comment: "Spoken label and tooltip of the pill that removes Rick's screen annotations on this display")
        Button(action: onClear) {
            Label(String(localized: "Clear", bundle: .module, comment: "Pill that removes Rick's screen annotations on this display"), systemImage: "xmark")
                .font(.rickRowEmphasis)
                .foregroundStyle(Color.rickTextPrimary)
                .padding(.horizontal, RickSpacing.md)
                .padding(.vertical, RickSpacing.sm)
                .frame(minHeight: RickSize.minHit)
                .contentShape(Capsule())
        }
        .buttonStyle(.rick(.ghost, size: .bare))
        .rickGlass(Capsule(), interactive: true, shadow: false)
        .fixedSize()
        .environment(\.controlActiveState, .key)
        .environment(\.colorScheme, .dark)
        .accessibilityLabel(hint)
        .help(hint)
        .onGeometryChange(for: CGSize.self, of: \.size) { fitted = $0 }
        .onChange(of: fitted, initial: true) { _, size in onSize(size) }
    }
}

// MARK: Chips

/// The card of a panel or image, in its own small window beside what it is about, with a close button. It reports its fitted size so the
/// window follows the content.
struct BoardChipView: View {
    let item: BoardItem
    /// The most the chip may grow to, relative to the display it is on; longer content scrolls.
    let maxSize: CGSize
    let canInsert: Bool
    let onSize: @MainActor (CGSize) -> Void
    let onClose: @MainActor () -> Void
    let onCopy: @MainActor () -> Void
    let onInsert: @MainActor () async -> BoardInsertOutcome

    @State private var outcome: BoardInsertOutcome?
    @State private var copied = false
    @State private var inserting = false
    @State private var fitted = CGSize.zero
    @State private var unmeasured = false

    /// Shares of `maxSize.height`.
    private static let bodyShare: CGFloat = 0.75, headingShare: CGFloat = 0.2, imageShare: CGFloat = 0.6
    /// Headings leave room for the close button beside them.
    private static let headingWidthShare: CGFloat = 0.85
    private static var close: String { String(localized: "Close", bundle: .module, comment: "Spoken label and tooltip of the x that closes a screen card") }

    private var inner: CGFloat { max(0, maxSize.width - 2 * RickSpacing.md) }
    private var title: String? { item.title.flatMap { $0.isEmpty ? nil : $0 } }
    private var text: String? { item.text.flatMap { $0.isEmpty ? nil : $0 } }

    var body: some View {
        card(imagePath: item.kind == .image ? item.imagePath ?? "" : nil)
            .foregroundStyle(Color.rickTextPrimary)
            .buttonStyle(.rick())
            .padding(RickSpacing.md)
            .rickGlass(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous), shadow: false)
            .fixedSize()
            .environment(\.controlActiveState, .key)
            .environment(\.colorScheme, .dark)
            .onGeometryChange(for: CGSize.self, of: \.size) { fitted = $0 }
            .onPreferenceChange(BoardUnmeasured.self) { unmeasured = $0 }
            .onChange(of: unmeasured ? CGSize.zero : fitted, initial: true) { _, size in onSize(size) }
    }

    private func card(imagePath: String?) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .top, spacing: RickSpacing.sm) {
                if let title { BoardText(text: title, font: .rickTitle, maxWidth: inner * Self.headingWidthShare, maxHeight: maxSize.height * Self.headingShare) }
                Spacer(minLength: 0)
                RickCloseButton(Text(Self.close), action: onClose).foregroundStyle(Color.rickTextSecondary).help(Self.close)
            }
            if let imagePath {
                BoardImage(path: imagePath, generation: item.generation, limit: CGSize(width: inner, height: maxSize.height * Self.imageShare))
                if let text { BoardText(text: text, font: .rickCaption, maxWidth: inner, maxHeight: maxSize.height * Self.headingShare) }
            } else {
                if let text { BoardText(text: text, font: .rickBody, maxWidth: inner, maxHeight: maxSize.height * Self.bodyShare) }
                actions
            }
        }
    }

    private var actions: some View {
        HStack(spacing: RickSpacing.sm) {
            Button(copied ? String(localized: "Copied", bundle: .module, comment: "A screen card's Copy button just after it copied the card's text")
                   : String(localized: "Copy", bundle: .module, comment: "Button on a screen card that copies its text")) {
                onCopy()
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            }
            if canInsert {
                Button(String(localized: "Insert", bundle: .module, comment: "Button on a screen card that types its text into the field the person was using")) {
                    inserting = true
                    outcome = nil
                    Task {
                        outcome = await onInsert()
                        inserting = false
                    }
                }
                .buttonStyle(.rick(.primary))
                .disabled(inserting)
            }
            if let hint = outcome?.hint { Text(hint).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
        }
    }
}


/// True while any text in the chip has not been measured yet, so the chip does not report the size of its padding alone.
private struct BoardUnmeasured: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// Wrapping text that sizes to its content up to `maxWidth` by `maxHeight`, then scrolls. The size is measured on an unconstrained copy
/// first because a window can only be fitted to a size the view has already reported.
private struct BoardText: View {
    let text: String
    let font: Font
    let maxWidth: CGFloat
    let maxHeight: CGFloat

    @State private var natural = CGSize.zero

    var body: some View {
        ScrollView {
            Text(text).font(font).frame(width: natural.width, alignment: .leading)
        }
        .scrollDisabled(natural.height <= maxHeight)
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: natural.width, height: min(natural.height, maxHeight))
        .preference(key: BoardUnmeasured.self, value: natural.height == 0)
        .background(alignment: .topLeading) {
            Color.clear
                .frame(width: maxWidth, height: 0)
                .overlay(alignment: .topLeading) {
                    Text(text).font(font)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGSize.self, of: \.size) { natural = CGSize(width: ceil($0.width), height: ceil($0.height)) }
                }
        }
    }
}

/// The picture of an image card. A file that is not there yet shows a placeholder and is looked for again for a while, so a caller can
/// draw the card first and write the file after.
private struct BoardImage: View {
    let path: String
    /// Changes on every draw of the card, which restarts a search that gave up.
    let generation: Int
    /// The most the picture may take, in points.
    let limit: CGSize

    @Environment(\.displayScale) private var scale
    @State private var image: CGImage?
    @State private var gaveUp = false

    private struct LoadKey: Hashable {
        let path: String
        let generation: Int
        let side: Int
    }

    /// Share of `limit` the placeholder takes.
    private static let placeholderShare: CGSize = CGSize(width: 0.6, height: 0.4)
    private static let retries = 60
    private static let retryDelay = Duration.milliseconds(500)

    var body: some View {
        Group {
            if let image {
                let fit = Self.fit(CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale), in: limit)
                Image(decorative: image, scale: scale)
                    .resizable()
                    .frame(width: fit.width, height: fit.height)
                    .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous)
                    .fill(Color.rickSurface)
                    .frame(width: limit.width * Self.placeholderShare.width, height: limit.height * Self.placeholderShare.height)
                    .overlay {
                        VStack(spacing: RickSpacing.xxs) {
                            Image(systemName: "photo").font(.rickIcon)
                            Text(waiting).font(.rickFootnote).multilineTextAlignment(.center)
                        }
                        .foregroundStyle(Color.rickTextSecondary)
                    }
            }
        }
        .task(id: LoadKey(path: path, generation: generation, side: Int((max(limit.width, limit.height) * scale).rounded()))) {
            image = nil
            gaveUp = false
            guard !path.isEmpty else { return }
            let longest = max(limit.width, limit.height) * scale
            for _ in 0..<Self.retries {
                if let loaded = await BoardThumbnail.load(path, longestSide: longest) { image = loaded; return }
                try? await Task.sleep(for: Self.retryDelay)
                if Task.isCancelled { return }
            }
            gaveUp = true
        }
    }

    private var waiting: String {
        if path.isEmpty { String(localized: "No image", bundle: .module, comment: "Placeholder on a screen image card that has no file") }
        else if gaveUp { String(localized: "Image not found", bundle: .module, comment: "Placeholder on a screen image card whose file never appeared") }
        else { String(localized: "Waiting for image", bundle: .module, comment: "Placeholder on a screen image card while its file is still being written") }
    }

    private static func fit(_ size: CGSize, in limit: CGSize) -> CGSize {
        let factor = min(1, limit.width / max(size.width, 1), limit.height / max(size.height, 1))
        return CGSize(width: size.width * factor, height: size.height * factor)
    }
}

/// Decodes at display size, so a full-resolution screenshot never sits in memory at full size.
private enum BoardThumbnail {
    @concurrent static func load(_ path: String, longestSide: CGFloat) async -> CGImage? {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(longestSide, 1),
                                        kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
