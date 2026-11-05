import Accelerate
import Foundation

/// One value per bar, 0...1, lowest frequency first. 0 is rest.
typealias Bands = SIMD8<Float>

/// Splits live audio into `Bands.scalarCount` log-spaced speech bands, a hop at a time.
/// Owned by the audio tap, which is its only caller: every buffer is allocated at `init`, so `process` allocates nothing and never blocks.
/// Per window it costs one Hann multiply and one real FFT, O(n log n) with n = 2048 (1024 below 32 kHz), plus O(n) to sum the bands.
final class BandAnalyzer {
    static let lowHz: Float = 80
    static let highHz: Float = 4000
    /// How long one value stays on screen when a tap buffer delivers several at once; the mic hands over ~100 ms at a time.
    static let playoutSpacing = 0.02

    /// The fewest FFT bins a band sums. Fewer swing with each noise burst, so room hiss would flicker the lowest bars.
    private static let minBins = 3
    /// Below this many dB above a band's own noise floor a bar stays at rest, which hides room noise and mic hiss.
    private static let gate: Float = 12
    /// Speech is weaker up high, so each band's excess over the gate is scaled up by `1 + tilt * band`.
    private static let tilt: Float = 0.1
    /// The loudest excess maps to full height, but never less than this, so silence is not amplified into a full-height wiggle.
    private static let minRange: Float = 24
    private static let topAttack: Float = 0.04
    private static let topDecayPerSecond: Float = 4
    private static let floorFall: Float = 0.3
    private static let floorRisePerSecond: Float = 1.5
    /// The floor follows the room both ways for this long after the first sound, since a mic's first moments are not its steady level.
    private static let settleSeconds: Float = 0.5
    private static let silence: Float = -100
    private static let floorLimits: ClosedRange<Float> = -90 ... -55

    private let n: Int
    private let hop: Int
    let hopSeconds: Float
    private let log2n: vDSP_Length
    private let fft: FFTSetup
    private let ranges: [Range<Int>]
    private let scale: Float
    private let window: UnsafeMutablePointer<Float>
    private let history: UnsafeMutablePointer<Float>
    private let work: UnsafeMutablePointer<Float>
    private let power: UnsafeMutablePointer<Float>
    private var split: DSPSplitComplex
    private var fresh = 0
    private var floors = [Float](repeating: floorLimits.lowerBound, count: Bands.scalarCount)
    private var started = false
    private var settling: Int
    private var top = minRange * 2

    /// The loudest band of the last window in dB below full scale, before any gating, so a caller can compare it with what it expects to hear. Read it from inside `process`'s `emit`.
    private(set) var loudness = silence

    init(sampleRate: Double) {
        n = sampleRate >= 32_000 ? 2048 : 1024
        hop = n / 2
        hopSeconds = Float(hop) / Float(sampleRate)
        settling = Int(Self.settleSeconds / hopSeconds)
        log2n = vDSP_Length(n.trailingZeroBitCount)
        fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        let hann = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
        window = .allocate(capacity: n)
        window.initialize(from: hann, count: n)
        history = .allocate(capacity: n)
        history.initialize(repeating: 0, count: n)
        work = .allocate(capacity: n)
        work.initialize(repeating: 0, count: n)
        power = .allocate(capacity: n / 2)
        power.initialize(repeating: 0, count: n / 2)
        let re = UnsafeMutablePointer<Float>.allocate(capacity: n / 2), im = UnsafeMutablePointer<Float>.allocate(capacity: n / 2)
        re.initialize(repeating: 0, count: n / 2)
        im.initialize(repeating: 0, count: n / 2)
        split = DSPSplitComplex(realp: re, imagp: im)
        // A full-scale sine reads 0.5 (its mean square) in the bins around it.
        scale = 1 / (2 * Float(n) * vDSP.sumOfSquares(hann))

        let binHz = Float(sampleRate) / Float(n)
        let high = min(Self.highHz, Float(sampleRate) * 0.45)
        let count = Bands.scalarCount
        let edges = (0 ... count).map { Int((Self.lowHz * powf(high / Self.lowHz, Float($0) / Float(count)) / binHz).rounded(.up)) }
        ranges = (0 ..< count).map { edges[$0] ..< max(edges[$0] + Self.minBins, edges[$0 + 1]) }
    }

    deinit {
        vDSP_destroy_fftsetup(fft)
        window.deallocate(); history.deallocate(); work.deallocate(); power.deallocate()
        split.realp.deallocate(); split.imagp.deallocate()
    }

    /// Calls `emit` once per hop of audio (about 47 times a second at 48 kHz), with the bands of the last window. Any buffer length works.
    func process(_ samples: UnsafePointer<Float>, count: Int, _ emit: (Bands) -> Void) {
        var read = 0
        while read < count {
            let take = min(count - read, hop - fresh)
            (history + (n - hop + fresh)).update(from: samples + read, count: take)
            read += take
            fresh += take
            guard fresh == hop else { continue }
            fresh = 0
            emit(analyzeWindow())
            history.update(from: history + hop, count: n - hop)
        }
    }

    private func analyzeWindow() -> Bands {
        vDSP_vmul(history, 1, window, 1, work, 1, vDSP_Length(n))
        work.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
        vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        vDSP_zvmags(&split, 1, power, 1, vDSP_Length(n / 2))

        var decibels = Bands()
        for band in 0 ..< Bands.scalarCount {
            var sum: Float = 0
            vDSP_sve(power + ranges[band].lowerBound, 1, &sum, vDSP_Length(ranges[band].count))
            decibels[band] = 10 * log10f(sum * scale + 1e-12)
        }
        loudness = decibels.max()
        // A mic opens on digital silence; learning that as the noise floor would pin every bar at full height until it rose.
        guard decibels.max() > Self.silence else { return .zero }

        var excess = Bands()
        var loudest: Float = 0
        for band in 0 ..< Bands.scalarCount {
            if settling > 0 { floors[band] = (floors[band] + (decibels[band] - floors[band]) * (started ? Self.floorFall : 1)).clamped(to: Self.floorLimits) }
            else if decibels[band] < floors[band] { floors[band] += (decibels[band] - floors[band]) * Self.floorFall }
            else { floors[band] = min(floors[band] + Self.floorRisePerSecond * hopSeconds, Self.floorLimits.upperBound) }
            let above = max(0, decibels[band] - floors[band] - Self.gate) * (1 + Self.tilt * Float(band))
            excess[band] = above
            loudest = max(loudest, above)
        }
        started = true
        settling = max(0, settling - 1)
        top += loudest > top ? (loudest - top) * Self.topAttack : -Self.topDecayPerSecond * hopSeconds
        top = max(top, Self.minRange)
        return (excess / top).clamped(lowerBound: .zero, upperBound: Bands(repeating: 1))
    }
}

private extension Float {
    func clamped(to range: ClosedRange<Float>) -> Float { min(max(self, range.lowerBound), range.upperBound) }
}
