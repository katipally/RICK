import AVFoundation
import RDesign
import SwiftUI

/// How Rick sounds: the voice and the speaking rate, for voice conversations and read-aloud. Kept on this iPhone.
struct VoiceSettingsSection: View {
    @AppStorage(VoicePreferences.voiceKey) private var voice = ""
    @AppStorage(VoicePreferences.rateKey) private var rate = Double(AVSpeechUtteranceDefaultSpeechRate)
    @State private var options: [VoiceCatalog.Option] = []
    @State private var personalVoice = AVSpeechSynthesizer.personalVoiceAuthorizationStatus
    @State private var sample: SpeechSynth?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Section {
            let stacked = typeSize.isAccessibilitySize
            let voices = Picker("Voice", selection: $voice) {
                Text("Automatic").tag("")
                ForEach(options) { Text(verbatim: label(of: $0)).tag($0.id) }
            }
            .task { options = VoiceCatalog.options() }
            .onDisappear { sample?.stop() }
            if stacked { voices.pickerStyle(.navigationLink) } else { voices }
            let slower = Text("Slower").font(.rickFootnote), faster = Text("Faster").font(.rickFootnote)
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text("Speaking rate")
                Slider(value: $rate, in: Double(VoicePreferences.rates.lowerBound)...Double(VoicePreferences.rates.upperBound)) {
                    Text("Speaking rate")
                } minimumValueLabel: { if !stacked { slower } } maximumValueLabel: { if !stacked { faster } }
                if stacked { HStack { slower; Spacer(minLength: RickSpacing.sm); faster } }
            }
            Button { preview() } label: { Text("Hear it").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                .buttonStyle(.rick(.secondary))
            if personalVoice == .notDetermined {
                Button { Task { await allowPersonalVoice() } } label: { Text("Use my Personal Voice").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                    .buttonStyle(.rick(.secondary))
            }
        } header: {
            RickSectionHeader(title: "Voice").textCase(nil)
        } footer: {
            Text("Used when Rick talks with you and when you ask it to read a message aloud. Premium voices sound best and download in Settings, under Accessibility, Spoken Content.")
        }
        .listRowBackground(Color.rickSurface)
    }

    private func label(of option: VoiceCatalog.Option) -> String {
        if option.isPersonal { return String(localized: "\(option.name), Personal Voice") }
        switch option.quality {
        case .premium: return String(localized: "\(option.name), Premium")
        case .enhanced: return String(localized: "\(option.name), Enhanced")
        default: return option.name
        }
    }

    private func preview() {
        let synth = sample ?? SpeechSynth()
        sample = synth
        Task {
            try? await VoiceAudio.beginPlayback()
            _ = await synth.speak(String(localized: "Hi, I'm Rick. This is how I sound."))
            VoiceAudio.endPlayback()
        }
    }

    private func allowPersonalVoice() async {
        personalVoice = await withCheckedContinuation { continuation in
            AVSpeechSynthesizer.requestPersonalVoiceAuthorization { @Sendable status in continuation.resume(returning: status) }
        }
        options = VoiceCatalog.options()
    }
}
