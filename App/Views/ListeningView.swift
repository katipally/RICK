import SwiftUI

extension RickMark {
    /// The mark as the voice's indicator: at rest until audio arrives, then the bands' latest levels.
    @MainActor static func listening(_ voice: VoiceController?, bands: LatestBands) -> RickMark {
        RickMark(live: {
            guard let voice, voice.phase == .listening else { _ = bands.rest(); return .idle }
            let levels = bands.update(voice.dueBands())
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
