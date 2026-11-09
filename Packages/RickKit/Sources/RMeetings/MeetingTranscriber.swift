import AVFoundation
import Foundation
import RHome
import Speech

enum TranscriptionError: Error, LocalizedError {
    case unsupportedLocale(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedLocale(let identifier): "On-device transcription does not support \(identifier)."
        case .failed(let reason): reason
        }
    }
}

/// Turns a meeting's recorded files into transcript lines with `SpeechAnalyzer` and `SpeechTranscriber`, on device. Each channel is its own track, so the two speakers
/// are exactly Me (the microphone files) and Them (the system audio files); there is no per-person labeling.
enum MeetingTranscriber {
    /// A Me line that repeats a Them line this closely in time is the microphone hearing the speakers, and is dropped.
    static let echoWindowMS = 1_500
    /// Shorter lines ("yeah", "okay") are real acknowledgements that happen to match, so they are kept.
    static let echoMinWords = 4

    /// Transcribes every file, the two channels side by side and the files of a channel in order, installing the language model first when this Mac lacks it.
    /// A file that fails is skipped and logged; it throws only when nothing at all could be read. O(audio length), faster than real time on device.
    static func transcribe(files: [MeetingAudioFile], folder: URL, locale: Locale = .current) async throws -> [MeetingLine] {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { throw TranscriptionError.unsupportedLocale(locale.identifier) }
        try await install(for: supported)
        var firstError: Error?
        var perChannel: [MeetingChannel: [MeetingLine]] = [:]
        try await withThrowingTaskGroup(of: (MeetingChannel, [MeetingLine], Error?).self) { group in
            for channel in MeetingChannel.allCases {
                group.addTask {
                    var lines: [MeetingLine] = [], failure: Error?
                    for file in files where file.channel == channel {
                        try Task.checkCancellation()
                        do { lines += try await transcribe(file, in: folder, locale: supported) } catch is CancellationError { throw CancellationError() } catch {
                            RickLog.error("Meeting transcription skipped \(file.file): \(error.localizedDescription)")
                            failure = failure ?? error
                        }
                    }
                    return (channel, lines, failure)
                }
            }
            for try await (channel, lines, failure) in group {
                perChannel[channel] = lines
                firstError = firstError ?? failure
            }
        }
        let merged = merge(me: perChannel[.me] ?? [], them: perChannel[.them] ?? [])
        if merged.isEmpty, let firstError { throw firstError }
        return merged
    }

    private static func install(for locale: Locale) async throws {
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        guard await AssetInventory.status(forModules: [module]) != .installed, let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
        try await request.downloadAndInstall()
    }

    private static func transcribe(_ file: MeetingAudioFile, in folder: URL, locale: Locale) async throws -> [MeetingLine] {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let source = try AVAudioFile(forReading: folder.appendingPathComponent(file.file))
        let results = Task { () -> [MeetingLine] in
            var lines: [MeetingLine] = []
            for try await result in transcriber.results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let start = file.offsetMS + Int((result.range.start.seconds * 1000).rounded()), length = Int((result.range.duration.seconds * 1000).rounded())
                lines.append(MeetingLine(channel: file.channel, startMS: start, endMS: start + max(length, 0), text: text))
            }
            return lines
        }
        return try await withTaskCancellationHandler {
            do {
                if let last = try await analyzer.analyzeSequence(from: source) { try await analyzer.finalizeAndFinish(through: last) } else { await analyzer.cancelAndFinishNow() }
            } catch {
                results.cancel()
                throw error
            }
            return try await results.value
        } onCancel: {
            results.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    /// Both channels in time order, without the Me lines that echo a Them line. Both inputs are sorted by start and the scan moves forward only: O(n log n) for the sort.
    static func merge(me: [MeetingLine], them: [MeetingLine]) -> [MeetingLine] {
        let them = them.sorted { $0.startMS < $1.startMS }
        var low = 0
        let kept = me.sorted { $0.startMS < $1.startMS }.filter { line in
            let spoken = words(line.text)
            guard spoken.count >= echoMinWords else { return true }
            while low < them.count, them[low].startMS < line.startMS - echoWindowMS { low += 1 }
            var index = low
            while index < them.count, them[index].startMS <= line.startMS + echoWindowMS {
                if words(them[index].text) == spoken { return false }
                index += 1
            }
            return true
        }
        return (kept + them).sorted { ($0.startMS, $0.channel.rawValue) < ($1.startMS, $1.channel.rawValue) }
    }

    private static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    /// The transcript as the summarizer reads it: one line per utterance, `[m:ss] Me: words`.
    static func text(of lines: [MeetingLine]) -> String {
        lines.map { line in
            let seconds = line.startMS / 1000
            return "[\(seconds / 60):" + String(format: "%02d", seconds % 60) + "] \(line.channel.label): \(line.text)"
        }.joined(separator: "\n")
    }
}
