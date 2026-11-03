import ImageIO
import RCore
import SwiftUI

struct ImagePart: View {
    let node: WidgetNode

    var body: some View {
        switch node.mode {
        case .gallery?: GalleryView(node: node)
        case .people?: PeopleView(node: node)
        default: EmptyView()
        }
    }
}

private struct Thumbnail: @unchecked Sendable { let image: CGImage }

/// Decoded at display size, never full size, and kept by file name so paging back does not decode again.
@MainActor private let thumbnails = NSCache<NSString, Box>()
private final class Box { let thumbnail: Thumbnail; init(_ thumbnail: Thumbnail) { self.thumbnail = thumbnail } }

private func decode(_ data: Data, maxPixel: Int) -> Thumbnail? {
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return Thumbnail(image: image)
}

/// An attachment from the app's own store, or the item's symbol while it loads and wherever no store is reachable.
private struct PictureView: View {
    let item: WidgetNode.Item
    var maxPixel = 1_000
    @Environment(\.cardAttachments) private var attachments
    @State private var loaded: Thumbnail?

    var body: some View {
        let file = item.attachmentFile
        Group {
            if let loaded {
                Image(decorative: loaded.image, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: item.symbol ?? "photo").font(.largeTitle).foregroundStyle(Color.rickTextTertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: [file ?? "", attachments?.id ?? ""]) {
            guard let file, let attachments else { loaded = nil; return }
            let key = "\(file)@\(maxPixel)" as NSString
            if let hit = thumbnails.object(forKey: key) { loaded = hit.thumbnail; return }
            guard let data = attachments.data(file) else { loaded = nil; return }
            loaded = await Task.detached { decode(data, maxPixel: maxPixel) }.value
            if let loaded { thumbnails.setObject(Box(loaded), forKey: key) }
        }
    }
}

private struct GalleryView: View {
    let node: WidgetNode
    @State private var page: Int? = 0
    @State private var enlarged: Int?
    @State private var viewport: CGFloat = 280
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var items: [WidgetNode.Item] { node.items ?? [] }
    private var current: Int { min(page ?? 0, max(0, items.count - 1)) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let title = node.text, !title.isEmpty { Text(title).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            if let enlarged, items.indices.contains(enlarged) {
                enlargedView(items[enlarged])
            } else if items.isEmpty {
                Text("No pictures").font(Font.rickRow).foregroundStyle(Color.rickTextSecondary)
            } else {
                strip
                if items.count > 1 { pager }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var strip: some View {
        let still = reduceMotion
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: RickSpacing.md) {
                ForEach(items.indices, id: \.self) { index in
                    tile(items[index], index: index, width: items.count == 1 ? min(viewport, 420) : min(viewport * 0.8, 320))
                        .scrollTransition(axis: .horizontal) { content, phase in
                            content.scaleEffect(phase.isIdentity || still ? 1 : 0.95).opacity(phase.isIdentity ? 1 : RickOpacity.dimmed)
                        }
                        .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $page, anchor: .leading)
        .scrollClipDisabled()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewport = max(1, $0) }
    }

    private func tile(_ item: WidgetNode.Item, index: Int, width: CGFloat) -> some View {
        Button { enlarged = index } label: {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Color.clear.frame(height: width * 0.75)
                    .overlay { PictureView(item: item) }
                    .background(Color.rickSurface)
                    .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).strokeBorder(Color.rickStroke, lineWidth: 1))
                if !item.title.isEmpty { Text(item.title).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(2) }
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title.isEmpty ? "Picture \(index + 1)" : item.title)
        .accessibilityHint("Enlarges the picture")
    }

    private var pager: some View {
        HStack(spacing: RickSpacing.sm) {
            Button { go(-1) } label: { Image(systemName: "chevron.left") }.disabled(current == 0).accessibilityLabel("Previous picture")
            HStack(spacing: RickSpacing.xxs) {
                ForEach(items.indices, id: \.self) { Circle().fill($0 == current ? Color.rickTextPrimary : Color.rickTextTertiary.opacity(RickOpacity.dimmed)).frame(width: 6, height: 6) }
            }
            .frame(maxWidth: .infinity).accessibilityHidden(true)
            Text("\(current + 1) / \(items.count)").font(Font.rickCaption.monospacedDigit()).foregroundStyle(Color.rickTextSecondary)
            Button { go(1) } label: { Image(systemName: "chevron.right") }.disabled(current >= items.count - 1).accessibilityLabel("Next picture")
        }
        .buttonStyle(.rick())
    }

    private func go(_ step: Int) {
        withAnimation(reduceMotion ? nil : RickMotion.page) { page = min(max(current + step, 0), items.count - 1) }
    }

    private func enlargedView(_ item: WidgetNode.Item) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            Color.clear.frame(maxWidth: .infinity).aspectRatio(4 / 3, contentMode: .fit)
                .overlay { PictureView(item: item, maxPixel: 2_000).scaledToFit() }
                .background(Color.rickSurface)
                .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
            HStack {
                if !item.title.isEmpty { Text(item.title).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(3) }
                Spacer(minLength: RickSpacing.sm)
                Button("Close") { enlarged = nil }.buttonStyle(.rick(size: .compact))
            }
        }
    }
}

private struct PeopleView: View {
    let node: WidgetNode
    @State private var showNames = false
    @State private var wide = false
    @ScaledMetric private var diameter = 36.0

    private static let visible = 6
    private var people: [WidgetNode.Item] { node.items ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let title = node.text, !title.isEmpty { Text(title).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            if people.isEmpty {
                Text("No people").font(Font.rickRow).foregroundStyle(Color.rickTextSecondary)
            } else if wide {
                HStack(alignment: .top, spacing: RickSpacing.lg) { stack; names }
            } else {
                Button { showNames.toggle() } label: { stack }.buttonStyle(.plain).accessibilityHint(showNames ? "Hides the names" : "Shows the names")
                if showNames { names }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { $0.size.width >= 420 } action: { wide = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.summary)
    }

    private var stack: some View {
        let shown = Array(people.prefix(Self.visible)), extra = people.count - shown.count
        return HStack(spacing: -diameter * 0.3) {
            ForEach(shown.indices, id: \.self) { avatar(shown[$0]).zIndex(Double(shown.count - $0)) }
            if extra > 0 { badge(Text("+\(extra)").foregroundStyle(Color.rickTextPrimary), fill: Color.rickSurface).zIndex(0) }
        }
    }

    private func avatar(_ person: WidgetNode.Item) -> some View {
        let hue = Double(person.title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fffffff } % 360) / 360
        let initials = Self.initials(person.title)
        let symbol = person.symbol ?? (initials.isEmpty ? "person.fill" : nil)
        let face = symbol.map { AnyView(Image(systemName: $0)) } ?? AnyView(Text(initials))
        return badge(face.foregroundStyle(Color.rickOnAccent), fill: .rickIdentity(hue: hue))
    }

    private func badge(_ content: some View, fill: Color) -> some View {
        content.font(.system(size: diameter * 0.4, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.6)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(fill))
            .overlay(Circle().strokeBorder(Color.rickStroke, lineWidth: 1.5))
    }

    private var names: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            ForEach(people.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Text(people[index].title).font(Font.rickRow).foregroundStyle(Color.rickTextPrimary)
                    if let detail = people[index].detail { Text(detail).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func initials(_ name: String) -> String {
        let words = name.split(separator: " ")
        guard let first = words.first?.first else { return "" }
        return String([first, words.count > 1 ? words.last?.first : nil].compactMap { $0 }).uppercased()
    }
}
