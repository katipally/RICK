import CoreGraphics
import Foundation

/// What a model is shown of one window capture: a region of it, shrunk to what the model can afford. Its x and y are pixels of the shown image, and this maps them
/// back onto the capture, whose pixels a pixel act and the driver use.
struct ModelView: Sendable, Equatable {
    /// Pixels of the capture.
    let capture: CGSize
    /// The part of the capture shown, in capture pixels.
    let region: CGRect
    /// Pixels of the shown image.
    let size: CGSize

    var isCropped: Bool { region.size != capture }

    /// The capture as it is, for a model that is given coordinates but no image.
    static func whole(_ capture: CGSize) -> ModelView { ModelView(capture: capture, region: CGRect(origin: .zero, size: capture), size: capture) }

    /// The whole capture within `maxPixels`, unless its text would be too small to read and a crop to where the text is would not be: then that crop. `text` is the boxes of the
    /// capture's recognised text, in capture pixels. A crop never drops text, only the margins around it, padded by a vision patch at the scale of the whole view. `limit` is what the provider takes
    /// without shrinking the image itself. O(n log n) for n boxes.
    static func choose(capture: CGSize, text: [CGRect], maxPixels: Int, limit: ImageBudget.Limit) -> ModelView {
        let all = CGRect(origin: .zero, size: capture)
        let whole = ModelView(capture: capture, region: all, size: ImageBudget.shown(capture, maxPixels: maxPixels, limit: limit))
        let content = text.reduce(CGRect.null) { $0.union($1) }
        guard !content.isNull, !whole.reads(text) else { return whole }
        let pad = CGFloat(ImageBudget.patch) / whole.scale
        let region = content.insetBy(dx: -pad, dy: -pad).integral.intersection(all)
        let crop = ModelView(capture: capture, region: region, size: ImageBudget.shown(region.size, maxPixels: maxPixels, limit: limit))
        return crop.reads(text) ? crop : whole
    }

    /// Shown pixels per capture pixel.
    var scale: CGFloat { size.width / region.width }

    /// The least height, in shown pixels, at which a line of text is read reliably: half a vision patch.
    static let legibleHeight = CGFloat(ImageBudget.patch) / 2

    /// Whether the text in this view is tall enough to read: its median box is at least `legibleHeight` high.
    private func reads(_ text: [CGRect]) -> Bool {
        guard !text.isEmpty else { return true }
        let heights = text.map(\.height).sorted()
        return heights[heights.count / 2] * scale >= Self.legibleHeight
    }

    /// A pixel of the shown image as a pixel of the capture.
    func capturePixel(x: Int, y: Int) -> (x: Int, y: Int) {
        let point = captureRect(CGRect(x: x, y: y, width: 0, height: 0)).origin
        return (Int(point.x.rounded()), Int(point.y.rounded()))
    }

    /// A rect of the shown image as a rect of the capture. Linear, so one unit square maps every point.
    func captureRect(_ rect: CGRect) -> CGRect {
        let scaleX = region.width / size.width, scaleY = region.height / size.height
        return CGRect(x: region.minX + rect.minX * scaleX, y: region.minY + rect.minY * scaleY, width: rect.width * scaleX, height: rect.height * scaleY)
    }

    /// A rect of the capture as a rect of the shown image.
    func shownRect(_ rect: CGRect) -> CGRect {
        let scaleX = size.width / region.width, scaleY = size.height / region.height
        return CGRect(x: (rect.minX - region.minX) * scaleX, y: (rect.minY - region.minY) * scaleY, width: rect.width * scaleX, height: rect.height * scaleY)
    }

    /// A rect of the shown image as global screen points, `window` being the window's frame now: the whole way from what the model aimed at to where an event is posted.
    func screenRect(_ rect: CGRect, window: CGRect) -> CGRect { PixelFrame.screenRect(captureRect(rect), capture: capture, window: window) }

    /// A rect of the screen as a rect of the shown image, the inverse of `screenRect`.
    func shownRect(screen rect: CGRect, window: CGRect) -> CGRect { shownRect(PixelFrame.pixelRect(rect, capture: capture, window: window)) }

    func shown(_ text: DesktopText) -> DesktopText {
        let rect = shownRect(text.rect)
        return DesktopText(text: text.text, x: Int(rect.midX), y: Int(rect.midY), rect: rect)
    }

    /// The image the model is shown: `image` cropped to the region and resized. `image` is the capture.
    func render(_ image: CGImage) -> CGImage {
        let part = isCropped ? image.cropping(to: region) ?? image : image
        return ImageBudget.resize(part, width: Int(size.width), height: Int(size.height))
    }

    /// `render` as the JPEG the model is attached, off the main actor: the resize and the encode took 8 to 60 ms for a 5 to 15 MP capture (`CapturePerfTests`).
    @concurrent func jpeg(_ image: CGImage) async -> Data? { ImageBudget.jpeg(render(image)) }
}
