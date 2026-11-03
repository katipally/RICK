import SwiftUI

/// Eight capsules, one per speech band from low to high, fixed in place and mirrored around the middle; only their heights move.
/// At silence each rests as a dot. The bars gap out to whatever width they are offered, and they are still when not listening.
/// A leaf: it alone pulls band values from `voice` (unobserved), so voice activity never reaches the views around it.
/// Under Reduce Motion the bars still follow the voice, but each shows its band as heard, with no attack or release smoothing.
struct VoiceWaveform: View {
    let voice: VoiceController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bars = BarSmoother()
    nonisolated static let maxHeight: CGFloat = 16
    nonisolated fileprivate static let barWidth: CGFloat = 3
    nonisolated static let idealWidth: CGFloat = barWidth * CGFloat(Bands.scalarCount) + RickSpacing.xxs * CGFloat(Bands.scalarCount - 1)

    var body: some View {
        let listening = voice.phase == .listening
        let tint = Color.rickAccent.opacity(listening ? 1 : RickOpacity.dimmed)
        TimelineView(.animation(minimumInterval: RickMotion.Waveform.frameInterval(reduceMotion: reduceMotion), paused: !listening)) { context in
            let levels = listening
                ? bars.advance(to: context.date.timeIntervalSinceReferenceDate, target: voice.dueBands(), smooth: !reduceMotion)
                : bars.rest()
            Canvas { canvas, size in canvas.fill(Self.path(in: size, levels: levels), with: .color(tint)) }
        }
        .frame(minWidth: Self.barWidth * CGFloat(Bands.scalarCount), idealWidth: Self.idealWidth, maxWidth: Self.idealWidth)
        .frame(height: Self.maxHeight)
    }

    nonisolated private static func path(in size: CGSize, levels: Bands) -> Path {
        var path = Path()
        let count = CGFloat(Bands.scalarCount)
        let gap = max(0, (size.width - barWidth * count) / (count - 1))
        for band in 0 ..< Bands.scalarCount {
            let height = barWidth + (size.height - barWidth) * CGFloat(levels[band])
            path.addRoundedRect(in: CGRect(x: (barWidth + gap) * CGFloat(band), y: (size.height - height) / 2, width: barWidth, height: height),
                                cornerSize: CGSize(width: barWidth / 2, height: barWidth / 2), style: .continuous)
        }
        return path
    }
}

/// The listening indicator as Rick's mark: each dot swells with the speech bands, which it averages down to its six dots and smooths itself.
/// A leaf like `VoiceWaveform`, so it alone pulls band values from `voice`; `BarSmoother` only holds the latest here.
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
/// does not change how it feels). Advanced from the waveform's timeline, so nothing runs while it is paused.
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

    /// Forgets the levels, for when the waveform is not listening.
    func rest() -> Bands {
        (target, shown, clock) = (Bands(), Bands(), nil)
        return shown
    }
}
