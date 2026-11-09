import AVFoundation
import Foundation
import RHome
import Synchronization
import Testing
@testable import RMeetings

private let rate = 16_000.0

private func tone(seconds: Double, amplitude: Float, format: AVAudioFormat? = nil) -> AVAudioPCMBuffer {
    let format = format ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate * seconds))!
    buffer.frameLength = buffer.frameCapacity
    for index in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][index] = amplitude * sin(Float(index) * 0.1) }
    return buffer
}

private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("writer-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func seconds(of file: URL) throws -> Double {
    let audio = try AVAudioFile(forReading: file)
    return Double(audio.length) / audio.processingFormat.sampleRate
}

@Test func aChannelRotatesToANewFileEverySixtySecondsAndEveryFileIsReadable() async throws {
    let directory = try folder()
    let opened = Mutex<[MeetingAudioFile]>([])
    let writer = ChannelWriter(channel: .them, folder: directory, origin: 1_000, device: { "Test device" }, opened: { file in opened.withLock { $0.append(file) } })
    for second in 0..<150 { writer.append(tone(seconds: 1, amplitude: 0.3), hostSeconds: 1_000 + Double(second)) }
    await writer.finish()

    let files = opened.withLock { $0 }
    #expect(files.map(\.file) == ["them.m4a", "them.2.m4a", "them.3.m4a"])
    #expect(files.map(\.offsetMS) == [0, 60_000, 120_000])
    #expect(files.allSatisfy { $0.channel == .them && $0.device == "Test device" })
    let lengths = try files.map { try seconds(of: directory.appendingPathComponent($0.file)) }
    #expect(abs(lengths[0] - 60) < 0.5 && abs(lengths[1] - 60) < 0.5 && abs(lengths[2] - 30) < 0.5)
    #expect(writer.heardSound)
}

@Test func aFormatChangeAndARotationRequestEachOpenTheNextFile() async throws {
    let directory = try folder()
    let opened = Mutex<[MeetingAudioFile]>([])
    let writer = ChannelWriter(channel: .me, folder: directory, origin: 0, device: { nil }, opened: { file in opened.withLock { $0.append(file) } })
    writer.append(tone(seconds: 1, amplitude: 0.3), hostSeconds: 0)
    writer.append(tone(seconds: 1, amplitude: 0.3), hostSeconds: 1)
    try await Task.sleep(for: .milliseconds(500))
    writer.requestRotation()
    writer.append(tone(seconds: 1, amplitude: 0.3), hostSeconds: 2)
    writer.append(tone(seconds: 1, amplitude: 0.3, format: AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)), hostSeconds: 3)
    await writer.finish()
    #expect(opened.withLock { $0.map(\.file) } == ["me.m4a", "me.2.m4a", "me.3.m4a"])
    #expect(opened.withLock { $0.map(\.offsetMS) } == [0, 2_000, 3_000])
}

@Test func silenceIsNotSoundAndAppendingAfterFinishIsDropped() async throws {
    let directory = try folder()
    let opened = Mutex(0)
    let writer = ChannelWriter(channel: .them, folder: directory, origin: 0, device: { nil }, opened: { _ in opened.withLock { $0 += 1 } })
    writer.append(tone(seconds: 1, amplitude: 0.0005), hostSeconds: 0)
    await writer.finish()
    #expect(!writer.heardSound && opened.withLock { $0 } == 1)
    writer.append(tone(seconds: 1, amplitude: 0.3), hostSeconds: 1)
    try await Task.sleep(for: .milliseconds(100))
    #expect(!writer.heardSound)
}

@Test func theQueueDropsBuffersBeyondItsLimitInsteadOfGrowing() async throws {
    let directory = try folder()
    let writer = ChannelWriter(channel: .me, folder: directory, origin: 0, device: { nil }, opened: { _ in })
    let big = tone(seconds: 0.05, amplitude: 0.3)
    for index in 0..<(ChannelWriter.queueLimit * 4) { writer.append(big, hostSeconds: Double(index) * 0.05) }
    await writer.finish()
    let length = try seconds(of: directory.appendingPathComponent("me.m4a"))
    #expect(length <= Double(ChannelWriter.queueLimit * 4) * 0.05 + 0.5)
}
