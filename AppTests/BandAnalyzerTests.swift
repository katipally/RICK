@testable import Rick
import XCTest

final class BandAnalyzerTests: XCTestCase {
    private let rates: [Double] = [48_000, 44_100, 16_000]

    private func tone(_ hz: Double, amplitude: Float, rate: Double, seconds: Double) -> [Float] {
        (0 ..< Int(rate * seconds)).map { amplitude * Float(sin(2 * .pi * hz * Double($0) / rate)) }
    }

    /// Faint broadband hiss, the same every call.
    private func hiss(rate: Double, seconds: Double) -> [Float] {
        var seed: UInt32 = 12345
        return (0 ..< Int(rate * seconds)).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.002
        }
    }

    private func frames(_ samples: [Float], rate: Double, chunk: Int = 4800, using analyzer: BandAnalyzer? = nil) -> [Bands] {
        let analyzer = analyzer ?? BandAnalyzer(sampleRate: rate)
        var out: [Bands] = []
        samples.withUnsafeBufferPointer { all in
            var start = 0
            while start < all.count {
                let count = min(chunk, all.count - start)
                analyzer.process(all.baseAddress! + start, count: count) { out.append($0) }
                start += count
            }
        }
        return out
    }

    private func settled(_ tone: [Float], rate: Double) -> Bands {
        frames(hiss(rate: rate, seconds: 1) + tone, rate: rate).last!
    }

    private func loudestBand(_ bands: Bands) -> Int { (0 ..< Bands.scalarCount).max { bands[$0] < bands[$1] }! }

    func testSilenceStaysAtRestWithoutNaN() {
        for rate in rates {
            let zero = frames([Float](repeating: 0, count: Int(rate)), rate: rate)
            XCTAssertFalse(zero.isEmpty)
            XCTAssertTrue(zero.allSatisfy { $0 == .zero }, "\(rate)")
            let quiet = frames(hiss(rate: rate, seconds: 3), rate: rate)
            XCTAssertTrue(quiet.suffix(quiet.count / 2).allSatisfy { $0.max() < 0.05 }, "hiss alone rests at \(rate)")
        }
    }

    func testLowToneLightsALowBandAndHighToneAHighBandAtEveryRate() {
        for rate in rates {
            let low = settled(tone(200, amplitude: 0.3, rate: rate, seconds: 0.5), rate: rate)
            XCTAssertLessThanOrEqual(loudestBand(low), 1, "200 Hz at \(rate): \(low)")
            XCTAssertGreaterThan(low.max(), 0.5)
            XCTAssertEqual(low[Bands.scalarCount - 1], 0, "200 Hz leaves the top band at rest at \(rate)")
            let high = settled(tone(3_000, amplitude: 0.3, rate: rate, seconds: 0.5), rate: rate)
            XCTAssertGreaterThanOrEqual(loudestBand(high), 5, "3 kHz at \(rate): \(high)")
            XCTAssertGreaterThan(high.max(), 0.5)
            XCTAssertEqual(high[0], 0, "3 kHz leaves the bottom band at rest at \(rate)")
        }
    }

    func testLoudToneReadsHigherThanQuietOne() {
        let rate = 48_000.0
        let loud = settled(tone(1_000, amplitude: 0.5, rate: rate, seconds: 0.4), rate: rate)
        let analyzer = BandAnalyzer(sampleRate: rate)
        _ = frames(hiss(rate: rate, seconds: 1) + tone(1_000, amplitude: 0.5, rate: rate, seconds: 1.5), rate: rate, using: analyzer)
        let quiet = frames(tone(1_000, amplitude: 0.02, rate: rate, seconds: 0.4), rate: rate, using: analyzer).last!
        let band = loudestBand(loud)
        XCTAssertGreaterThan(loud[band], quiet[band] + 0.2)
        XCTAssertGreaterThan(loud[band], 0.8)
    }

    func testAnyBufferLengthGivesTheSameFramesAsOneBigBuffer() {
        let rate = 48_000.0
        let signal = hiss(rate: rate, seconds: 0.5) + tone(500, amplitude: 0.3, rate: rate, seconds: 1)
        let whole = frames(signal, rate: rate, chunk: signal.count)
        for chunk in [1, 7, 480, 1000, 4096, 4800, 9999] {
            XCTAssertEqual(frames(signal, rate: rate, chunk: chunk), whole, "chunk \(chunk)")
        }
        XCTAssertEqual(frames([], rate: rate), [])
    }

    func testFrameRateIsAboutFortySevenPerSecondAtDesktopRates() {
        for rate in [48_000.0, 44_100] {
            let count = frames([Float](repeating: 0.1, count: Int(rate) * 2), rate: rate).count
            XCTAssertEqual(Double(count) / 2, rate / 1024, accuracy: 1)
        }
    }

    func testLoudNonsenseInputStaysInRange() {
        let rate = 48_000.0
        let clipped = frames(tone(1_000, amplitude: 50, rate: rate, seconds: 1), rate: rate)
        XCTAssertTrue(clipped.allSatisfy { $0.min() >= 0 && $0.max() <= 1 })
    }
}
