import AVFoundation
import RLink

/// Draws the Mac's H.264 stream on a display layer, which decodes by itself. It only draws frames it can trust: it waits for a keyframe after any epoch change, gap or renderer failure.
@MainActor
final class VideoRenderer {
    let layer = AVSampleBufferDisplayLayer()
    /// The pixel size of the last keyframe; zero until one is drawn.
    private(set) var size = CGSize.zero

    private var epoch: UInt16?
    private var lastSeq: UInt32 = 0
    private var waiting = true
    private var parameterSets: [Data] = []
    private var format: CMVideoFormatDescription?
    private var drawn = 0
    private var dropped = 0
    /// The current gap is already in `dropped`, and the Mac was asked for a keyframe, so the deltas that wait for it add nothing.
    private var gapCounted = false
    /// The smallest arrival-minus-pts seen, in µs. Arrival minus this is how late a frame came, whatever the two clocks' offset.
    private var baseline: Int64?
    private var late: Int64 = 0
    private var reported = ContinuousClock.now

    init() { layer.videoGravity = .resize }

    /// Draws the frame, or returns false when it was dropped and the stream needs a new keyframe. O(payload bytes).
    func show(_ frame: MediaFrame) -> Bool {
        if frame.epoch != epoch {
            flush(clearing: false)
            (epoch, baseline) = (frame.epoch, nil)
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { flush(clearing: false) }
        if frame.keyframe {
            (waiting, gapCounted) = (false, false)
        } else if waiting {
            return lose()
        } else if frame.seq != lastSeq &+ 1 {
            flush(clearing: false)
            return lose()
        }
        guard let sample = sample(frame) else {
            waiting = true
            return lose()
        }
        renderer.enqueue(sample)
        lastSeq = frame.seq
        drawn += 1
        if frame.keyframe { size = CGSize(width: frame.width, height: frame.height) }
        let drift = Int64(DispatchTime.now().uptimeNanoseconds / 1000) - Int64(truncatingIfNeeded: frame.pts)
        let floor = min(baseline ?? drift, drift)
        (baseline, late) = (floor, max(late, drift - floor))
        return true
    }

    /// A new stream starts: forget the old one's numbering but leave the last picture up until the next keyframe replaces it.
    func reset() {
        (epoch, baseline, waiting, gapCounted, drawn, dropped, late, reported) = (nil, nil, true, false, 0, 0, 0, .now)
    }

    /// Nothing from the Mac stays on screen.
    func clear() {
        flush(clearing: true)
        size = .zero
        reset()
    }

    /// What the last second looked like, then starts the next one.
    func report() -> (fps: Double, dropped: Int, lateMs: Int, lastSeq: UInt32) {
        let now = ContinuousClock.now
        let seconds = max(now - reported, .milliseconds(1)) / .seconds(1)
        defer { (drawn, dropped, late, reported) = (0, 0, 0, now) }
        return (Double(drawn) / seconds, dropped, Int(late / 1000), lastSeq)
    }

    private func flush(clearing: Bool) {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: clearing, completionHandler: nil)
        waiting = true
    }

    private func lose() -> Bool {
        if !gapCounted { dropped += 1 }
        gapCounted = true
        return false
    }

    private func sample(_ frame: MediaFrame) -> CMSampleBuffer? {
        if frame.keyframe, frame.parameterSets != parameterSets || format == nil {
            format = Self.format(of: frame.parameterSets)
            parameterSets = frame.parameterSets
        }
        let length = frame.payload.count
        var block: CMBlockBuffer?
        var sample: CMSampleBuffer?
        var sizes = [length]
        guard let format, length > 0,
              CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0, blockBufferOut: &block) == noErr,
              let block,
              frame.payload.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length) }) == noErr,
              CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &sizes, sampleBufferOut: &sample) == noErr,
              let sample,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return nil }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        for (key, value) in [(kCMSampleAttachmentKey_DisplayImmediately, true), (kCMSampleAttachmentKey_NotSync, !frame.keyframe)] {
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(key).toOpaque(), Unmanaged.passUnretained(value ? kCFBooleanTrue : kCFBooleanFalse).toOpaque())
        }
        return sample
    }

    private static func format(of sets: [Data]) -> CMVideoFormatDescription? {
        let bytes = sets.flatMap { $0 }
        let sizes = sets.map(\.count)
        guard !bytes.isEmpty, !sizes.contains(0) else { return nil }
        var format: CMVideoFormatDescription?
        let status = bytes.withUnsafeBufferPointer { buffer in
            var offset = 0
            let pointers = sizes.map { size in
                defer { offset += size }
                return buffer.baseAddress! + offset
            }
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }
}
