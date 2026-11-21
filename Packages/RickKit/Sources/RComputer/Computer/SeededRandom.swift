import Foundation

/// SplitMix64, so a seed always gives the same motion and typing. O(1) per draw.
struct SeededRandom: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) * 0x1p-53 }

    mutating func uniform(_ low: Double, _ high: Double) -> Double { low + (high - low) * unit() }

    /// Box-Muller.
    mutating func normal() -> Double { (-2 * log(1 - unit())).squareRoot() * cos(2 * .pi * unit()) }

    /// A lognormal draw whose own mean and standard deviation are the arguments, in the unit of the caller.
    mutating func lognormal(_ mean: Double, _ deviation: Double) -> Double {
        let ratio = (deviation * deviation) / (mean * mean)
        return mean / (1 + ratio).squareRoot() * exp(normal() * log(1 + ratio).squareRoot())
    }

    mutating func chance(_ probability: Double) -> Bool { unit() < probability }
}
