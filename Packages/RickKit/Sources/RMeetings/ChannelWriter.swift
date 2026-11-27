import Accelerate
import AVFoundation
import Foundation
import RHome
import Synchronization

extension AVAudioPCMBuffer {
    /// A buffer that owns its samples. Audio engines reuse the buffers they hand out, so anything kept past the callback must be copied.
    func copied() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
        copy.frameLength = frameLength
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        for (from, to) in zip(source, UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)) {
            if let input = from.mData, let output = to.mData { memcpy(output, input, Int(min(from.mDataByteSize, to.mDataByteSize))) }
        }
        return copy
    }
}

/// Writes one channel of a meeting to numbered AAC files, off the audio thread. A change of format, a request to rotate (the input device changed) or a minute of audio
/// closes the file and opens the next one; a write that fails drops that stretch and carries on with a fresh file, so recording never stops by itself.
final class ChannelWriter: @unchecked Sendable {
    /// Buffers waiting for the disk beyond this are dropped rather than growing without bound: about a minute of audio.
    static let queueLimit = 600
    /// Below this RMS a buffer counts as silence. About -54 dBFS, above the noise floor of a hot microphone and below quiet speech.
    static let soundThreshold: Float = 0.002
    /// A failed write waits this long before the next file is tried.
    static let retryAfter = 1.0
    /// An .m4a is unreadable until closed, so a file holds at most this much audio and a crash loses at most this much.
    static let segmentSeconds = 60.0

    private struct Handoff: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        let host: Double
    }

    private let channel: MeetingChannel
    private let folder: URL
    private let origin: Double
    private let device: @Sendable () -> String?
    private let opened: @Sendable (MeetingAudioFile) -> Void
    private let queue: DispatchQueue
    private let queued = Mutex(0)
    private let closed = Mutex(false)
    private let rotation = Mutex(false)
    private let sound = Mutex((last: Date(), heard: false))

    // Confined to `queue`.
    private var file: AVAudioFile?
    private var format: AVAudioFormat?
    private var index = 0
    private var segmentFrames = 0.0
    private var finished = false
    private var blockedUntil = 0.0

    /// `origin` is the meeting's start on `HostClock`. `opened` runs on the writer's queue each time a file opens, with its offset from the start.
    init(channel: MeetingChannel, folder: URL, origin: Double, device: @escaping @Sendable () -> String?, opened: @escaping @Sendable (MeetingAudioFile) -> Void) {
        self.channel = channel
        self.folder = folder
        self.origin = origin
        self.device = device
        self.opened = opened
        queue = DispatchQueue(label: "com.katipally.rick.meetings.writer.\(channel.rawValue)", qos: .utility)
    }

    var lastSound: Date { sound.withLock(\.last) }
    var heardSound: Bool { sound.withLock(\.heard) }

    /// The next buffer starts a new file, for a device change that keeps the same format.
    func requestRotation() { rotation.withLock { $0 = true } }

    /// `buffer` must be a copy the caller no longer touches. Dropped when finished or when the disk is too far behind.
    func append(_ buffer: AVAudioPCMBuffer, hostSeconds: Double) {
        guard !closed.withLock({ $0 }) else { return }
        let admitted = queued.withLock { count in
            guard count < Self.queueLimit else { return false }
            count += 1
            return true
        }
        guard admitted else { return }
        let handoff = Handoff(buffer: buffer, host: hostSeconds)
        queue.async { [self] in
            queued.withLock { $0 -= 1 }
            guard !finished else { return }
            write(handoff.buffer, host: handoff.host)
        }
    }

    /// Returns once every buffer appended before the call has been written.
    func drained() async { await withCheckedContinuation { continuation in queue.async { continuation.resume() } } }

    /// Takes no more buffers, writes those already queued and closes the file.
    func finish() async {
        closed.withLock { $0 = true }
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                finished = true
                file?.close()
                file = nil
                continuation.resume()
            }
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer, host: Double) {
        measure(buffer)
        if host < blockedUntil { return }
        let rotate = rotation.withLock { let was = $0; $0 = false; return was }
        if file == nil || rotate || format != buffer.format || segmentFrames >= Self.segmentSeconds * buffer.format.sampleRate {
            file?.close()
            file = nil
            guard open(for: buffer.format, host: host) else { blockedUntil = host + Self.retryAfter; return }
        }
        do {
            try file?.write(from: buffer)
            segmentFrames += Double(buffer.frameLength)
        } catch {
            RickLog.error("Meeting audio write failed on \(channel.rawValue): \(error.localizedDescription)")
            file?.close()
            file = nil
            blockedUntil = host + Self.retryAfter
        }
    }

    private func open(for format: AVAudioFormat, host: Double) -> Bool {
        index += 1
        let name = index == 1 ? "\(channel.rawValue).m4a" : "\(channel.rawValue).\(index).m4a"
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: Int(format.channelCount), AVEncoderBitRateKey: 48_000 * Int(format.channelCount)]
        do {
            file = try AVAudioFile(forWriting: folder.appendingPathComponent(name), settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        } catch {
            RickLog.error("Meeting audio file \(name) did not open: \(error.localizedDescription)")
            return false
        }
        self.format = format
        segmentFrames = 0
        opened(MeetingAudioFile(channel: channel, file: name, offsetMS: max(Int(((host - origin) * 1000).rounded()), 0), device: device()))
        return true
    }

    /// Notes whether the buffer carries sound. Only float samples are measured; any other format counts as sound.
    private func measure(_ buffer: AVAudioPCMBuffer) {
        var loud = true
        if let samples = buffer.floatChannelData, buffer.frameLength > 0 {
            var rms: Float = 0
            vDSP_rmsqv(samples[0], 1, &rms, vDSP_Length(buffer.frameLength))
            loud = rms > Self.soundThreshold
        }
        if loud { sound.withLock { $0 = (Date(), true) } }
    }
}

/// Records the microphone of a meeting. The app feeds it the buffers of its shared voice engine, which follows the system default input, so an AirPods or headset
/// switch arrives as a new format or as a default-input change; either one rotates to the next file (`me.2.m4a`) and the recording goes on.
public final class MicRecorder: Sendable {
    private let writer: ChannelWriter
    private let listener: AudioPropertyListener

    init(folder: URL, origin: Double, opened: @escaping @Sendable (MeetingAudioFile) -> Void) {
        let writer = ChannelWriter(channel: .me, folder: folder, origin: origin, device: { CoreAudioObject.defaultInputName() }, opened: opened)
        self.writer = writer
        listener = AudioPropertyListener(object: CoreAudioObject.system, selector: kAudioHardwarePropertyDefaultInputDevice, queue: .global(qos: .utility)) { writer.requestRotation() }
    }

    var lastSound: Date { writer.lastSound }

    /// Copies `buffer` and queues it; call it from the engine's input callback with the buffer and time it was given. Safe from any thread.
    public func append(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        guard let copy = buffer.copied() else { return }
        writer.append(copy, hostSeconds: HostClock.seconds(of: time))
    }

    func finish() async {
        listener.cancel()
        await writer.finish()
    }
}
