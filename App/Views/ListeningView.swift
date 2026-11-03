import SwiftUI

/// The listening indicator as Rick's mark: each dot swells with the speech bands, which it averages down to its six dots and smooths itself.
/// A leaf: it alone pulls band values from `voice`; `BarSmoother` only holds the latest here.
struct VoiceMark: View {
    let voice: VoiceController
    @State private var bars = BarSmoother()

    var body: some View {
        let listening = voice.phase == .listening
        RickMark(live: {
            guard listening else { _ = bars.rest(); return .idle }
            let levels = bars.advance(to: VoiceController.now, target: voice.dueBands(), smooth: false)
            return .listening(bands: levels.indices.map { levels[$0] })
        })
    }
}

/// Each bar rises fast and falls slowly toward the latest band values (coefficients are per 60 Hz frame, so a frame-rate change
/// does not change how it feels). Advanced only while listening, so nothing runs otherwise.
final class BarSmoother {
    private static let attack = RickMotion.Waveform.attack
    private static let release = RickMotion.Waveform.release
    private var target = Bands()
    private var shown = Bands()
    private var clock: Double?

    func advance(to now: Double, target next: Bands?, smooth: Bool) -> Bands {
        if let next { target = next }
        let frames = Float(min(now - (clock ?? now), 0.1) * 60)
        clock = now
        guard smooth else { shown = target; return shown }
        let rise = 1 - pow(1 - Self.attack, frames), fall = 1 - pow(1 - Self.release, frames)
        shown += (target - shown) * Bands(repeating: fall).replacing(with: rise, where: target .> shown)
        return shown
    }

    /// Forgets the levels, for when it is not listening.
    func rest() -> Bands {
        (target, shown, clock) = (Bands(), Bands(), nil)
        return shown
    }
}
