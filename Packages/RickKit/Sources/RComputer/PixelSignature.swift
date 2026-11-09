import CoreGraphics

/// A window's pixels boiled down to a 32x32 grayscale grid, to tell whether a gesture changed what is on screen when the accessibility tree cannot say.
public struct PixelSignature: Sendable, Equatable {
    static let side = 32
    /// How far a cell's gray must move, out of 255, to count. A blinking caret moves one cell by about 4; a focus ring or a changed digit moves more.
    static let cellDelta = 6
    private let cells: [UInt8]

    init(cells: [UInt8]) { self.cells = cells }

    /// One scaled draw into a 1 KiB buffer: O(pixels of the image), once. Nil when the buffer cannot be drawn into.
    public init?(_ image: CGImage) {
        var cells = [UInt8](repeating: 0, count: Self.side * Self.side)
        let drawn = cells.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: Self.side, height: Self.side, bitsPerComponent: 8, bytesPerRow: Self.side,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
            return true
        }
        guard drawn else { return nil }
        self.cells = cells
    }

    /// Whether any cell moved by `cellDelta` or more. O(cells).
    func differs(from other: PixelSignature) -> Bool {
        zip(cells, other.cells).contains { abs(Int($0) - Int($1)) >= Self.cellDelta }
    }

    /// The share of cells, 0 to 1, that moved by `cellDelta` or more. O(cells).
    public func fractionChanged(from other: PixelSignature) -> Double {
        Double(zip(cells, other.cells).count { abs(Int($0) - Int($1)) >= Self.cellDelta }) / Double(cells.count)
    }

    /// The share of cells, 0 to 1, whose gray is at most `level`. O(cells).
    public func share(atMost level: UInt8) -> Double {
        Double(cells.count { $0 <= level }) / Double(cells.count)
    }
}
