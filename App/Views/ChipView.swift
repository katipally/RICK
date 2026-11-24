import AppKit
import RChat
import SwiftUI

/// An attachment or mention as it sits inside the composer's text. It is drawn to an image because a text attachment is one glyph;
/// the editor shows that glyph, and removing it removes the chip as a unit.
struct ChipView: View {
    enum Icon: Hashable {
        case symbol(String)
        case app(path: String)
    }

    let icon: Icon
    let label: String
    /// The text line the chip sits in.
    let height: CGFloat
    /// The longest the label gets before it is cut in the middle.
    let labelWidth: CGFloat

    var body: some View {
        HStack(spacing: RickSpacing.xxs) {
            switch icon {
            case .symbol(let name): Image(systemName: name).font(.rickFootnote)
            case .app(let path): Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: height - RickSpacing.xxs, height: height - RickSpacing.xxs)
            }
            Text(label)
                .font(.rickCaption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: labelWidth)
        }
        .foregroundStyle(Color.rickTextSecondary)
        .padding(.horizontal, RickSpacing.sm)
        .frame(height: height)
        .background(Capsule().fill(Color.rickSurface))
        .environment(\.colorScheme, .dark)
    }
}

extension ComposerSegment {
    /// What a chip shows. Nil for text.
    @MainActor var chipLook: (icon: ChipView.Icon, label: String)? {
        switch self {
        case .text: nil
        case .attachment(let attachment): (.symbol(attachment.image == nil ? "doc.text" : "photo"), attachment.filename)
        case .mention(let mention):
            if mention.kind == .app, let path = AppCatalog.shared.apps.first(where: { $0.title == mention.name })?.detail {
                (.app(path: path), mention.name)
            } else {
                (.symbol(mention.kind.symbol), mention.name)
            }
        }
    }
}

@MainActor enum ChipRenderer {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 200
        return cache
    }()

    /// One chip image per look: typing next to a chip never renders it again.
    static func image(icon: ChipView.Icon, label: String, height: CGFloat, labelWidth: CGFloat, scale: CGFloat) -> NSImage {
        let key = "\(icon)|\(label)|\(height)|\(labelWidth)|\(scale)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let renderer = ImageRenderer(content: ChipView(icon: icon, label: label, height: height, labelWidth: labelWidth))
        renderer.scale = scale
        let image = renderer.nsImage ?? NSImage()
        image.accessibilityDescription = label
        cache.setObject(image, forKey: key)
        return image
    }
}

/// The glyph a chip is in the editor's text. It keeps its segment so the draft can be read back from the text.
final class ChipAttachment: NSTextAttachment {
    let segment: ComposerSegment

    init(_ segment: ComposerSegment) {
        self.segment = segment
        super.init(data: nil, ofType: nil)
    }

    required init?(coder: NSCoder) { nil }

    /// Draws the chip for `font`'s line and sits it on the text's baseline, so a line with chips is as tall as one without.
    @MainActor func render(font: NSFont, scale: CGFloat) {
        guard let look = segment.chipLook else { return }
        let height = ceil(font.ascender - font.descender)
        let image = ChipRenderer.image(icon: look.icon, label: look.label, height: height, labelWidth: 10 * font.pointSize, scale: scale)
        self.image = image
        bounds = CGRect(x: 0, y: font.descender, width: image.size.width, height: image.size.height)
    }
}
