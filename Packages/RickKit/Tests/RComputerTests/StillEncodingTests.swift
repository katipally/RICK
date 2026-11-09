import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import RComputer

@Suite struct StillEncodingTests {
    private func image(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("still-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aSyntheticImageRoundTripsThroughHEICWithNoTemporaryFileLeft() throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("1-1.heic")
        try ScreenCapture.writeHEIC(image(width: 64, height: 48), to: url)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect((decoded.width, decoded.height) == (64, 48))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["1-1.heic"])
    }

    @Test func aMissingFolderThrowsInsteadOfClaimingASavedStill() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gone-\(UUID().uuidString)/1-1.heic")
        #expect(throws: (any Error).self) { try ScreenCapture.writeHEIC(image(width: 8, height: 8), to: url) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
