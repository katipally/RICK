import CoreImage
import Foundation

/// A QR code as terminal text, so `rick pair` can show something a phone camera reads without leaving the terminal.
enum QRCode {
    /// Black on white whatever the terminal's theme, two modules per text row with half blocks, and a two-module quiet zone. O(modules).
    static func lines(_ text: String) -> [String]? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage else { return nil }
        let side = Int(image.extent.width), height = Int(image.extent.height)
        var pixels = [UInt8](repeating: 255, count: side * height)
        CIContext().render(image, toBitmap: &pixels, rowBytes: side, bounds: image.extent, format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        let quiet = 2
        func dark(_ x: Int, _ y: Int) -> Bool {
            // CoreImage's origin is the bottom left.
            (0..<side).contains(x - quiet) && (0..<height).contains(y - quiet) && pixels[(height - 1 - (y - quiet)) * side + (x - quiet)] < 128
        }
        let paint = "\u{1B}[30;47m", reset = "\u{1B}[0m"
        return stride(from: 0, to: height + 2 * quiet, by: 2).map { y in
            paint + (0..<side + 2 * quiet).map { x in
                switch (dark(x, y), dark(x, y + 1)) {
                case (true, true): "\u{2588}"
                case (true, false): "\u{2580}"
                case (false, true): "\u{2584}"
                case (false, false): " "
                }
            }.joined() + reset
        }
    }
}
