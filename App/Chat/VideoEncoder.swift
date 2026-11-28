import CoreMedia
import Foundation
import RLink
import VideoToolbox
import os

/// H.264 for the iPhone's video view. `submit` takes NV12 frames from any thread and `frames` yields them as `MediaFrame`s in order. Everything else runs on one serial queue.
/// `seq` counts only the frames yielded, so a frame dropped before encoding leaves no gap; it grows by exactly 1 per frame, and the phone reads any other jump as loss. `epoch` grows whenever the
/// codec session is rebuilt (a new size or rate), which always starts on a keyframe with fresh parameter sets.
/// Keyframes are on demand (`requestKeyframe`, at most one per second; one asked for during the cooldown is held, never lost). A screen that stops changing gets its last frame re-encoded
/// as a keyframe after 5 s, because the phone treats 12 s of silence as a dead stream.
final class VideoEncoder: @unchecked Sendable {
    private struct Counters {
        var epoch: UInt16, seq: UInt32
        var busy = false, failed = false
        var drops = 0
        var lastSent = ContinuousClock.now
    }

    private static let cooldown = 1.0
    private static let idle = Duration.seconds(5)
    /// Keyframes come on request, so the encoder's own interval only bounds how long a lost request could leave the phone without one.
    private static let naturalKeyInterval = 600

    let frames: AsyncStream<MediaFrame>
    private let continuation: AsyncStream<MediaFrame>.Continuation
    private let queue = DispatchQueue(label: "com.katipally.rick.video-encoder", qos: .userInteractive)
    private let counters: OSAllocatedUnfairLock<Counters>
    private var session: VTCompressionSession?
    private var shape: (width: Int, height: Int, bitrate: Int)?
    private var bitrate: Int, fps: Double
    private var last: CVPixelBuffer?
    private var pending = false, fresh = false, stopped = false
    private var lastKey: DispatchTime?
    private var lastMicros: Int64 = 0, origin: Int64?
    private var timer: (any DispatchSourceTimer)?

    /// `after` continues the numbering of an encoder this one replaces, so the phone never sees an epoch or a seq repeat.
    init(bitrate: Int, fps: Double, after: (epoch: UInt16, seq: UInt32) = (0, 0)) {
        (self.bitrate, self.fps) = (bitrate, fps)
        counters = OSAllocatedUnfairLock(initialState: Counters(epoch: after.epoch, seq: after.seq))
        (frames, continuation) = AsyncStream.makeStream(of: MediaFrame.self)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.refreshIfIdle() }
        timer.resume()
        self.timer = timer
    }

    /// The epoch and seq of the last frame yielded.
    var position: (epoch: UInt16, seq: UInt32) { counters.withLock { ($0.epoch, $0.seq) } }
    var epoch: UInt16 { position.epoch }
    /// Frames dropped because the previous one had not come back from the encoder.
    var drops: Int { counters.withLock { $0.drops } }
    /// True when no hardware H.264 session could be made, with or without low-latency rate control.
    var failed: Bool { counters.withLock { $0.failed } }

    func submit(_ pixels: CVPixelBuffer) {
        nonisolated(unsafe) let pixels = pixels
        queue.async { [self] in
            guard !stopped, !failed else { return }
            last = pixels
            encode(pixels, force: false)
        }
    }

    func requestKeyframe() {
        queue.async { [self] in
            pending = true
            fire()
        }
    }

    /// The next frame starts a session at the new rate and a new epoch, on a keyframe.
    func retune(bitrate: Int, fps: Double) {
        queue.async { [self] in
            (self.bitrate, self.fps) = (bitrate, fps)
            pending = true
            fire()
        }
    }

    /// Ends the frame stream and releases the session and the last frame, so no pixels outlive the view.
    func stop() {
        continuation.finish()
        queue.async { [self] in
            stopped = true
            timer?.cancel()
            timer = nil
            closeSession()
            last = nil
        }
    }

    // MARK: on the queue

    private func fire() {
        guard pending, !stopped, !failed else { return }
        if let ready = lastKey.map({ $0 + Self.cooldown }), ready > .now() { return queue.asyncAfter(deadline: ready) { [self] in fire() } }
        guard let last else { return }
        if !encode(last, force: true) { queue.asyncAfter(deadline: .now() + 0.02) { [self] in fire() } }
    }

    private func refreshIfIdle() {
        guard !stopped, let last, lastKey.map({ $0 + Self.cooldown <= .now() }) ?? true,
              counters.withLock({ !$0.busy && ContinuousClock.now - $0.lastSent >= Self.idle }) else { return }
        encode(last, force: true)
    }

    private func closeSession() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        (self.session, shape) = (nil, nil)
    }

    /// Whether the frame went to the encoder. Over budget (the previous frame has not returned) the newest frame wins: this one is dropped and counted.
    @discardableResult
    private func encode(_ pixels: CVPixelBuffer, force: Bool) -> Bool {
        let wanted = (width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels), bitrate: bitrate)
        if shape.map({ $0 != wanted }) ?? true {
            closeSession()
            guard let made = Self.makeSession(width: wanted.width, height: wanted.height, bitrate: bitrate, fps: fps) else {
                counters.withLock { $0.failed = true }
                return false
            }
            (session, shape, fresh) = (made, wanted, true)
            counters.withLock { $0.epoch &+= 1 }
        }
        guard let session, counters.withLock({ if $0.busy { $0.drops += 1; return false }; $0.busy = true; return true }) else { return false }
        let key = fresh || force || (pending && lastKey.map { $0 + Self.cooldown <= .now() } ?? true)
        let now = Int64(DispatchTime.now().uptimeNanoseconds / 1000)
        lastMicros = max(now, lastMicros + 1)
        let origin = self.origin ?? lastMicros
        self.origin = origin
        let micros = lastMicros
        let options = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: CMTime(value: micros, timescale: 1_000_000), duration: .invalid, frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, sample in
            self?.output(status, sample, micros: micros - origin)
        }
        guard status == noErr else {
            counters.withLock { $0.busy = false }
            closeSession()
            return false
        }
        if key { (pending, fresh, lastKey) = (false, false, .now()) }
        return true
    }

    /// Runs on the encoder's own thread, one frame at a time.
    private func output(_ status: OSStatus, _ sample: CMSampleBuffer?, micros: Int64) {
        defer { counters.withLock { $0.busy = false } }
        guard status == noErr, let sample, let block = sample.dataBuffer, let format = sample.formatDescription else { return }
        let notSync = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let keyframe = !notSync
        let length = CMBlockBufferGetDataLength(block)
        var payload = Data(count: length)
        guard length > 0, payload.withUnsafeMutableBytes({ CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }) == noErr else { return }
        var sets: [Data] = []
        if keyframe {
            var count = 0, headerLength: Int32 = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
            guard headerLength == 4 else { return counters.withLock { $0.failed = true } }
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer else { return }
                sets.append(Data(bytes: pointer, count: size))
            }
            guard !sets.isEmpty else { return }
        }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        let (data, parameterSets) = (payload, sets)
        counters.withLock { counters in
            counters.seq &+= 1
            counters.lastSent = .now
            continuation.yield(MediaFrame(epoch: counters.epoch, seq: counters.seq, keyframe: keyframe, pts: UInt64(max(0, micros)), width: Int(size.width), height: Int(size.height), parameterSets: parameterSets, payload: data))
        }
    }

    /// Hardware only. Low-latency rate control first, then without it, since some Macs refuse it for a given size.
    private static func makeSession(width: Int, height: Int, bitrate: Int, fps: Double) -> VTCompressionSession? {
        for lowLatency in [true, false] {
            var specification: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
            if lowLatency { specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            var made: VTCompressionSession?
            guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264, encoderSpecification: specification as CFDictionary,
                                             imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made) == noErr, let session = made else { continue }
            let properties: [CFString: Any] = [
                kVTCompressionPropertyKey_RealTime: true,
                kVTCompressionPropertyKey_AllowFrameReordering: false,
                kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Main_AutoLevel,
                kVTCompressionPropertyKey_AverageBitRate: bitrate,
                kVTCompressionPropertyKey_ExpectedFrameRate: fps,
                kVTCompressionPropertyKey_MaxKeyFrameInterval: naturalKeyInterval
            ]
            guard VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary) == noErr else {
                VTCompressionSessionInvalidate(session)
                continue
            }
            VTCompressionSessionPrepareToEncodeFrames(session)
            return session
        }
        return nil
    }
}
