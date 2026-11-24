@preconcurrency import AVFoundation
import Foundation
import RTools
import Speech

/// Turns a Telegram voice note (Ogg Opus) into words with the same on-device speech model the talk key uses. Nothing leaves the Mac.
enum VoiceNoteTranscriber {
    /// How long the analyzer may take to finish after the last sample, so a stalled one cannot hold the phone's message forever.
    private static let finishLimit = Duration.seconds(120)

    /// The words heard, trimmed; empty when the note held no speech. Throws when the file cannot be decoded or the language model is not installed.
    @concurrent static func transcribe(_ ogg: Data, locale: Locale) async throws -> String {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { throw VoiceError.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else { throw VoiceError.modelMissing }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
        let (inputs, builder) = AsyncStream<AnalyzerInput>.makeStream()
        let results = transcriber.results
        let words = Task { try await results.reduce(into: "") { $0 += String($1.text.characters) } }
        do {
            try await analyzer.start(inputSequence: inputs)
            let frames = try OggOpus.decode(ogg) { buffer in for input in try converter.convert(buffer, at: nil) { builder.yield(input) } }
            // An analyzer that never got audio never ends its results, so an empty note is not sent to it.
            guard frames > 0 else { throw CancellationError() }
            for input in try converter.flush() { builder.yield(input) }
            builder.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            guard let heard = await bounded(by: finishLimit, fallback: nil, { try? await words.value }) else { throw VoiceError.captureFailed("the speech model did not finish") }
            return heard.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch is CancellationError {
            builder.finish()
            words.cancel()
            await analyzer.cancelAndFinishNow()
            return ""
        } catch {
            builder.finish()
            words.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}
