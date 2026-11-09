import AVFoundation
import CoreVideo
import Foundation
import ImageIO
import RHome

/// Folds HEIC stills into fragmented HEVC MP4 chunks and records them in the store.
struct ChunkEncoder: Sendable {
    let store: TimelineStore
    let cadence: CaptureCadence

    /// Frames of one chunk share a day folder and a pixel size, because a video track has one size. `day` is the folder their stills are in,
    /// which can differ from `dayFolder(for:)` after a time zone change, so the chunk lands beside its frames.
    private struct Group: Hashable { var day: String; var width: Int; var height: Int }

    /// Milliseconds since the first frame, strictly increasing: a frame sharing or preceding its predecessor's time moves one millisecond past it.
    /// O(frames).
    static func presentationTimes(_ times: [Date]) -> [Int] {
        guard let first = times.first else { return [] }
        var result: [Int] = []
        for time in times {
            let ms = Int((time.timeIntervalSince(first) * 1000).rounded())
            result.append(max(ms, (result.last ?? -1) + 1))
        }
        return result
    }

    static func bitrate(width: Int, height: Int, cadence: CaptureCadence) -> Int {
        min(max(Int(Double(width * height) * cadence.bitsPerPixel), cadence.bitrateRange.lowerBound), cadence.bitrateRange.upperBound)
    }

    /// Compacts stills older than `cutoff`. `skip` holds frames to leave alone this run: unreadable images and groups that failed to encode; this adds any it newly finds.
    /// A failing group, and each unreadable or missing still, costs its frames one attempt (`TimelineStore.maxChunkAttempts` in all) and never stops the others. Returns frames chunked.
    /// Does nothing while another compaction or orphan sweep runs. O(batch) frames decoded and encoded.
    func compact(olderThan cutoff: Date, skip: inout Set<Int64>) async throws -> Int {
        try await store.whenIdle { try await compactPending(olderThan: cutoff, skip: &skip) } ?? 0
    }

    private func compactPending(olderThan cutoff: Date, skip: inout Set<Int64>) async throws -> Int {
        let pending = try await store.pendingStills(olderThan: cutoff, limit: cadence.compactBatch + skip.count).filter { !skip.contains($0.frameID) }.prefix(cadence.compactBatch)
        var groups: [Group: [PendingStill]] = [:]
        for still in pending { groups[Group(day: Self.folder(of: still), width: still.width, height: still.height), default: []].append(still) }
        var done = 0, chunks = 0, failed = 0
        let skippedBefore = skip.count
        defer { if done > 0 || failed > 0 || skip.count > skippedBefore { RickLog.info("Time Travel compaction: \(chunks) chunks, \(done) frames, \(failed) groups failed, \(skip.count - skippedBefore) frames skipped") } }
        for (group, stills) in groups.sorted(by: { $0.value[0].time < $1.value[0].time }) {
            try Task.checkCancellation()
            let relative = try await freePath(group, first: stills[0].time)
            guard let url = store.file(relative) else { continue }
            do {
                let written = try await Self.write(stills, to: url, directory: store.directory, cadence: cadence)
                let unreadable = Set(stills.map(\.frameID)).subtracting(written.map(\.frameID))
                skip.formUnion(unreadable)
                if !unreadable.isEmpty { try? await store.recordChunkFailure(Array(unreadable)) }
                guard !written.isEmpty else { try? FileManager.default.removeItem(at: url); continue }
                let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                let frames = written.enumerated().map { ChunkedFrame(frameID: $1.frameID, ordinal: $0, presentationMS: $1.presentationMS) }
                _ = try await store.commitChunk(NewChunk(path: relative, start: written[0].time, end: written[written.count - 1].time, bytes: bytes), frames: frames)
                done += frames.count
                chunks += 1
            } catch {
                // `freePath` found no row for this path and nothing commits one but the line above, so the file is ours and uncommitted.
                try? FileManager.default.removeItem(at: url)
                if error is CancellationError { throw error }
                failed += 1
                skip.formUnion(stills.map(\.frameID))
                try? await store.recordChunkFailure(stills.map(\.frameID))
            }
        }
        return done
    }

    private static func folder(of still: PendingStill) -> String {
        still.still.firstIndex(of: "/").map { String(still.still[..<$0]) } ?? TimelineStore.dayFolder(for: still.time)
    }

    /// `<day>/chunk-<millis>-<w>x<h>.mp4`, with `-2`, `-3`... appended while a chunk row already owns the name, so one never overwrites another.
    private func freePath(_ group: Group, first: Date) async throws -> String {
        let base = "\(group.day)/chunk-\(TimelineStore.millis(first))-\(group.width)x\(group.height)"
        var path = base + ".mp4", n = 2
        while try await store.hasChunk(path) {
            path = "\(base)-\(n).mp4"
            n += 1
        }
        return path
    }

    private struct Written { var frameID: Int64; var time: Date; var presentationMS: Int }

    /// Encodes the readable stills, in order, and returns the ones that made it.
    private static func write(_ stills: [PendingStill], to url: URL, directory: URL, cadence: CaptureCadence) async throws -> [Written] {
        let images = stills.compactMap { still -> (PendingStill, CGImage)? in
            guard let source = CGImageSourceCreateWithURL(directory.appendingPathComponent(still.still) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width == still.width, image.height == still.height else { return nil }
            return (still, image)
        }
        // HEVC wants even dimensions: an odd edge loses its last pixel row or column.
        guard let size = images.first.map({ ($0.1.width & ~1, $0.1.height & ~1) }), size.0 > 0, size.1 > 0 else { return [] }
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 1000)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: size.0, AVVideoHeightKey: size.1,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate(width: size.0, height: size.1, cadence: cadence), AVVideoMaxKeyFrameIntervalKey: 30]
        ])
        let attributes = CVPixelBufferCreationAttributes(pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA), size: CVImageSize(width: size.0, height: size.1))
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        let times = presentationTimes(images.map(\.0.time))
        do {
            for (index, (_, image)) in images.enumerated() {
                try Task.checkCancellation()
                try await receiver.append(try pixelBuffer(image, size: size, attributes), with: CMTime(value: CMTimeValue(times[index]), timescale: 1000))
            }
        } catch {
            writer.cancelWriting()
            throw error
        }
        receiver.finish()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ChunkError.cannotEncode }
        return images.enumerated().map { Written(frameID: $1.0.frameID, time: $1.0.time, presentationMS: times[$0]) }
    }

    private static func pixelBuffer(_ image: CGImage, size: (Int, Int), _ attributes: CVPixelBufferCreationAttributes) throws -> CVReadOnlyPixelBuffer {
        var buffer = try CVMutablePixelBuffer(attributes)
        let drawn = buffer.accessUnsafeMutableRawPlaneBytes { planes -> Bool in
            guard let plane = planes.first,
                  let context = CGContext(data: plane.bytes.baseAddress, width: size.0, height: size.1, bitsPerComponent: 8, bytesPerRow: plane.properties.bytesPerRow,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: size.1 - image.height, width: image.width, height: image.height))
            return true
        }
        guard drawn else { throw ChunkError.cannotEncode }
        return CVReadOnlyPixelBuffer(buffer)
    }

    enum ChunkError: Error { case cannotEncode }
}
