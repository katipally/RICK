import SwiftUI

/// The listening indicator as Rick's mark: six capsules that rise and fall with the voice's loudness, tallest in the middle and rippling outward.
/// A leaf: it alone pulls band values from `voice`; `LatestBands` only holds the latest here.
struct VoiceMark: View {
    let voice: VoiceController
    @State private var bars = LatestBands()

    var body: some View {
        let listening = voice.phase == .listening
        RickMark(live: {
            guard listening else { _ = bars.rest(); return .idle }
            let levels = bars.update(voice.dueBands())
            return .listening(bands: levels.indices.map { levels[$0] })
        }, aspect: RickSize.voiceMarkAspect)
    }
}

/// The latest band values, held between frames while listening.
final class LatestBands {
    private var shown = Bands()

    func update(_ next: Bands?) -> Bands {
        if let next { shown = next }
        return shown
    }

    /// Forgets the levels, for when it is not listening.
    func rest() -> Bands {
        shown = Bands()
        return shown
    }
}
