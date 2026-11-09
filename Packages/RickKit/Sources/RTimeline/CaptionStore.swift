import AVFoundation
import CoreGraphics
import Foundation
import GRDB
import ImageIO
import RHome

extension TimelineStore {
    /// A segment's text as it is embedded: what was on screen, then what its picture showed.
    static let embeddedText = "trim(s.digest || char(10) || coalesce(s.caption, ''), char(10))"

    /// Closed segments starting in `[from, to)` that have not been looked at, hold under `thinText` characters of screen text and lasted `minimumSeconds`, longest first.
    /// One that ended within `openSlack` of `now` may still be open and is left. O(log S + segments in the hour) through `segments_time`.
    func captionCandidates(from: Int64, to: Int64, now: Date, thinText: Int, minimumSeconds: Int) async throws -> [(id: Int64, digest: String)] {
        let openSince = Self.millis(now.addingTimeInterval(-Self.openSlack))
        return try await database.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, digest FROM segments WHERE kind = 'normal' AND caption IS NULL AND start_ts >= ? AND start_ts < ? AND end_ts < ? AND end_ts - start_ts >= ? AND length(digest) < ?
                ORDER BY end_ts - start_ts DESC, id
                """, arguments: [from, to, openSince, minimumSeconds * 1000, thinText]).map { ($0["id"], $0["digest"]) }
        }
    }

    /// The frame the picture is taken from: the first at or after the middle of the segment, else its last. Nil when no frame is left. O(log F).
    func captionFrame(of segment: Int64) async throws -> Int64? {
        try await database.writer.read { db in
            guard let span = try Row.fetchOne(db, sql: "SELECT start_ts, end_ts FROM segments WHERE id = ?", arguments: [segment]) else { return nil }
            return try Self.middleFrame(db, segment: segment, start: span["start_ts"], end: span["end_ts"])?["id"]
        }
    }

    static func middleFrame(_ db: Database, segment: Int64, start: Int64, end: Int64) throws -> Row? {
        try Row.fetchOne(db, sql: "SELECT id, ts FROM frames WHERE segment_id = ? AND ts >= ? ORDER BY ts LIMIT 1", arguments: [segment, (start + end) / 2])
            ?? Row.fetchOne(db, sql: "SELECT id, ts FROM frames WHERE segment_id = ? ORDER BY ts DESC LIMIT 1", arguments: [segment])
    }

    /// Keeps `caption` for the segment, empty when there is nothing to keep, and embeds the segment again so its meaning vector includes it. The marker characters
    /// search uses are blanked, so a caption cannot forge a highlight.
    func setCaption(_ segment: Int64, _ caption: String) async throws {
        let caption = String(caption.map { $0 == "\u{1}" || $0 == "\u{2}" ? " " : $0 })
        let text = try await database.writer.write { db -> String? in
            try db.execute(sql: "UPDATE segments SET caption = ? WHERE id = ?", arguments: [caption, segment])
            return try String.fetchOne(db, sql: "SELECT \(Self.embeddedText) FROM segments s WHERE s.id = ?", arguments: [segment])
        }
        guard !caption.isEmpty, let embedder, let text, let vector = try await TimelineDatabase.offCooperativePool({ embedder.unitVector(for: text) }) else { return }
        try await setVector(segmentID: segment, revision: embedder.revision, vector: vector)
    }
}

/// A stored frame's picture, decoded to at most `maxEdge` pixels on its longer side.
enum FrameImage {
    /// Nil when the file is gone or unreadable. A chunk is read at the exact presentation time. Decoding blocks, so call it off the main actor.
    static func decode(_ image: TimelineImage, maxEdge: Int) async -> CGImage? {
        switch image {
        case .missing: return nil
        case .still(let url):
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxEdge]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        case .chunk(let url, let presentationMS):
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxEdge, height: maxEdge)
            return try? await generator.image(at: CMTime(value: CMTimeValue(presentationMS), timescale: 1000)).image
        }
    }
}
