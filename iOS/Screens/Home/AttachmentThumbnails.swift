import ImageIO
import RDesign
import RStore
import RSync
import SwiftUI
import UIKit

extension EnvironmentValues {
    /// Fetches files and thumbnails that live in iCloud and are not on this phone yet. Nil until the app supplies it: nothing downloads.
    @Entry var attachmentFetcher: (any AttachmentFetching)?
}

/// Decoded thumbnails, at most 24 MB and 120 pictures, dropped whole when the system asks for memory. Keyed `file@pixels`.
final class Thumbnails: @unchecked Sendable {
    static let shared = Thumbnails()

    private static let byteLimit = 24 * 1_024 * 1_024
    private static let countLimit = 120
    /// Pictures decode at a multiple of this, so a small resize reuses what is cached.
    private static let pixelStep = 128
    private static let maxPixels = 1_280

    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.totalCostLimit = Self.byteLimit
        cache.countLimit = Self.countLimit
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [self] _ in cache.removeAllObjects() }
    }

    static func pixels(points: CGFloat, scale: CGFloat) -> Int {
        guard points > 0 else { return 0 }
        return min(maxPixels, Int((points * scale / CGFloat(pixelStep)).rounded(.up)) * pixelStep)
    }

    /// The picture at `pixels` on its longer side: from the cache, else ImageIO reads only what it needs of the file on this phone, else the cloud thumbnail.
    /// Never decodes the full image and never runs on the main actor. Nil when neither source has it. O(source pixels) once per file and size.
    func image(file: String, pixels: Int, directory: URL?, fetcher: (any AttachmentFetching)?) async -> UIImage? {
        let key = "\(file)@\(pixels)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let decoded = await Task.detached(priority: .utility) { () async -> UIImage? in
            if let directory, let source = CGImageSourceCreateWithURL(directory.appendingPathComponent(file) as CFURL, nil), let image = Self.downsample(source, pixels) { return image }
            guard let thumb = await fetcher?.thumbnail(file: file), let source = CGImageSourceCreateWithData(thumb.jpeg as CFData, nil) else { return nil }
            return Self.downsample(source, pixels)
        }.value
        if let decoded { cache.setObject(decoded, forKey: key, cost: Int(decoded.size.width * decoded.size.height) * 4) }
        return decoded
    }

    /// `ShouldCacheImmediately` puts the decode here, off the main actor, instead of at the first draw.
    private static func downsample(_ source: CGImageSource, _ pixels: Int) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: pixels]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }
}

/// One attached picture. It decodes at the size its frame needs and keeps the last picture while a resize asks for a new one.
/// `fill` crops to the frame it is given; without it the view follows the picture's own shape.
struct ThumbnailView: View {
    let file: String
    var fill = true

    @Environment(\.attachmentStore) private var store
    @Environment(\.attachmentFetcher) private var fetcher
    @Environment(\.displayScale) private var scale
    @State private var points: CGFloat = 0
    @State private var image: UIImage?
    @State private var failed = false
    @State private var attempts = 0

    private struct Request: Equatable {
        let file: String
        let pixels: Int
        let attempts: Int
    }

    private static let placeholderRatio = 4.0 / 3.0

    var body: some View {
        let request = Request(file: file, pixels: Thumbnails.pixels(points: points, scale: scale), attempts: attempts)
        Group {
            if fill {
                Color.rickSurfaceActive.overlay { picture(fitting: false) }.clipped()
            } else if image != nil {
                picture(fitting: true)
            } else {
                Color.rickSurfaceActive.overlay { picture(fitting: true) }.aspectRatio(Self.placeholderRatio, contentMode: .fit)
            }
        }
        .onGeometryChange(for: CGFloat.self) { max($0.size.width, $0.size.height) } action: { points = $0 }
        .task(id: request) {
            guard request.pixels > 0 else { return }
            failed = false
            if let loaded = await Thumbnails.shared.image(file: file, pixels: request.pixels, directory: store?.directory, fetcher: fetcher) { image = loaded } else if image == nil { failed = true }
        }
    }

    @ViewBuilder
    private func picture(fitting: Bool) -> some View {
        if let image {
            if fitting { Image(uiImage: image).resizable().scaledToFit() } else { Image(uiImage: image).resizable().scaledToFill() }
        } else if failed {
            Button { attempts += 1 } label: {
                Image(systemName: "arrow.clockwise").font(.rickIcon).foregroundStyle(Color.rickTextTertiary).frame(minWidth: RickSize.hitTarget, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Picture didn't load"))
            .accessibilityHint(Text("Tries again"))
        } else {
            Image(systemName: "photo").font(.rickIcon).foregroundStyle(Color.rickTextTertiary)
        }
    }
}
