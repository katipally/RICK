import Foundation
import RHome
import Synchronization
import Testing
@testable import RMeetings

/// Needs the System Audio Recording grant for the process running the tests and speakers that are on; run with `RICK_LIVE_AUDIO=1`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_LIVE_AUDIO"] == "1"))
func aProcessTapRecordsWhatAfplayPlaysAndTheTranscriberReadsIt() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let speech = directory.appendingPathComponent("speech.aiff")
    let say = Process()
    say.executableURL = URL(filePath: "/usr/bin/say")
    say.arguments = ["-o", speech.path, "The quarterly budget review moves to Thursday morning. Please send the report before then."]
    try say.run()
    say.waitUntilExit()

    let opened = Mutex<[MeetingAudioFile]>([])
    let recorder = try await SystemAudioRecorder.start(bundleID: nil, folder: directory, origin: HostClock.now(), opened: { file in opened.withLock { $0.append(file) } })
    try await Task.sleep(for: .seconds(1))
    let play = Process()
    play.executableURL = URL(filePath: "/usr/bin/afplay")
    play.arguments = [speech.path]
    try play.run()
    play.waitUntilExit()
    try await Task.sleep(for: .seconds(1))
    let heard = recorder.heardSound, scope = recorder.scope
    await recorder.stop()

    let files = opened.withLock { $0 }
    #expect(scope == .everything && files.first?.file == "them.m4a" && files.first?.channel == .them)
    #expect(heard)
    let lines = try await MeetingTranscriber.transcribe(files: files, folder: directory, locale: Locale(identifier: "en_US"))
    let text = lines.map(\.text).joined(separator: " ").lowercased()
    #expect(lines.allSatisfy { $0.channel == .them } && text.contains("budget") && text.contains("thursday"))
}
