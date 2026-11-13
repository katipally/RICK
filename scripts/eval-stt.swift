// Transcribes one audio file with Rick's engine settings and prints {"transcriber","text"} as JSON.
// Without --vocab it uses SpeechTranscriber; with --vocab "a,b" it uses DictationTranscriber with those contextual strings, as the app does.
// Usage: eval-stt --file x.wav [--vocab "Kubernetes,Rick"] [--locale en-US]
// Exit codes: 0 ok, 1 failure, 2 usage, 3 Speech permission missing, 4 model not installed (never downloaded here), 5 locale unsupported.
import AVFoundation
import Foundation
import Speech

func fail(_ message: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

var options: [String: String] = [:]
var rest = CommandLine.arguments.dropFirst()
while let key = rest.popFirst() {
    guard key.hasPrefix("--"), let value = rest.popFirst() else { fail("bad argument: \(key)", 2) }
    options[String(key.dropFirst(2))] = value
}
guard let path = options["file"] else { fail("usage: eval-stt --file x.wav [--vocab a,b] [--locale en-US]", 2) }
let vocabulary = (options["vocab"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
let requested = Locale(identifier: options["locale"] ?? "en-US")

// A host app without a Speech usage description is aborted by the system before this returns; the runner reads that as a skip.
let status = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
    SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
}
guard status == .authorized else { fail("Speech Recognition permission is \(status.rawValue) (need authorized)", 3) }

func transcribe<M: LocaleDependentSpeechModule>(_ module: M, context: AnalysisContext?, text: @escaping @Sendable (M.Result) -> String) async throws -> String {
    guard await AssetInventory.status(forModules: [module]) == .installed else { fail("speech model for \(requested.identifier) is not installed", 4) }
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let analyzer = SpeechAnalyzer(modules: [module])
    if let context { try await analyzer.setContext(context) }
    let collector = Task { try await module.results.reduce(into: "") { if $1.isFinal { $0 += text($1) } } }
    if let last = try await analyzer.analyzeSequence(from: file) {
        try await analyzer.finalizeAndFinish(through: last)
    } else {
        await analyzer.cancelAndFinishNow()
    }
    return try await collector.value
}

do {
    let transcriber: String, output: String
    if vocabulary.isEmpty {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else { fail("locale unsupported", 5) }
        transcriber = "SpeechTranscriber"
        output = try await transcribe(SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: []), context: nil) { String($0.text.characters) }
    } else {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: requested) else { fail("locale unsupported", 5) }
        transcriber = "DictationTranscriber"
        let context = AnalysisContext()
        context.contextualStrings[.general] = vocabulary
        output = try await transcribe(DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [], attributeOptions: []), context: context) { String($0.text.characters) }
    }
    let data = try JSONSerialization.data(withJSONObject: ["transcriber": transcriber, "text": output.trimmingCharacters(in: .whitespacesAndNewlines)], options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
} catch {
    fail("transcription failed: \(error)", 1)
}
