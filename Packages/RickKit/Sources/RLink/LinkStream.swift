import Foundation

/// The `LinkControl` kinds of live video. The phone sends keyframe and feedback; the Mac sends tier. The frames themselves are `LinkMessage.media`, not a control kind.
public enum StreamKind {
    public static let keyframe = "video.keyframe"
    public static let feedback = "video.feedback"
    public static let tier = "video.tier"
}

/// One encoded H.264 frame. `payload` is AVCC (each NAL unit behind a 4-byte big-endian length) and `parameterSets` are the SPS and PPS, present exactly on keyframes.
/// A frame is the whole `LinkMessage` body in binary, never JSON or base64; see `wire()` for the layout.
public struct MediaFrame: Sendable, Equatable {
    public var epoch: UInt16
    public var seq: UInt32
    public var keyframe: Bool
    /// Microseconds.
    public var pts: UInt64
    public var width: Int
    public var height: Int
    public var parameterSets: [Data]
    public var payload: Data

    public init(epoch: UInt16, seq: UInt32, keyframe: Bool, pts: UInt64, width: Int, height: Int, parameterSets: [Data], payload: Data) {
        (self.epoch, self.seq, self.keyframe, self.pts, self.width, self.height, self.parameterSets, self.payload) = (epoch, seq, keyframe, pts, width, height, parameterSets, payload)
    }
}

extension MediaFrame {
    /// First byte of a media message. JSON messages start with `{`, so the two never collide.
    static let tag: UInt8 = 0x01
    /// tag, flags, epoch, seq, pts, width, height, parameter set count.
    static let headerSize = 21

    /// The length of `wire()`, without building it.
    var wireSize: Int { Self.headerSize + parameterSets.reduce(0) { $0 + 2 + $1.count } + payload.count }

    /// Big-endian: tag u8, flags u8 (bit 0 keyframe, the rest zero), epoch u16, seq u32, pts u64, width u16, height u16, count u8,
    /// then `count` parameter sets (u16 length, bytes), then the payload to the end. O(bytes).
    func wire() throws -> Data {
        try validate()
        var out = Data(capacity: wireSize)
        out.put(Self.tag)
        out.put(UInt8(keyframe ? 1 : 0))
        out.put(epoch)
        out.put(seq)
        out.put(pts)
        out.put(UInt16(width))
        out.put(UInt16(height))
        out.put(UInt8(parameterSets.count))
        for set in parameterSets {
            out.put(UInt16(set.count))
            out.append(set)
        }
        out.append(payload)
        return out
    }

    /// Throws `.malformed` on a short, mis-tagged or inconsistent message. Every length is checked against what is left before it is used.
    init(wire: Data) throws {
        var reader = Reader(data: wire)
        guard try reader.int(1) == UInt64(Self.tag) else { throw LinkError.malformed }
        let flags = try reader.int(1)
        guard flags & ~1 == 0 else { throw LinkError.malformed }
        let epoch = UInt16(try reader.int(2)), seq = UInt32(try reader.int(4)), pts = try reader.int(8)
        let width = Int(try reader.int(2)), height = Int(try reader.int(2))
        var sets: [Data] = []
        for _ in 0..<(try reader.int(1)) { sets.append(Data(try reader.take(Int(try reader.int(2))))) }
        self.init(epoch: epoch, seq: seq, keyframe: flags == 1, pts: pts, width: width, height: height, parameterSets: sets, payload: Data(reader.rest))
        try validate()
    }

    /// Keyframes carry parameter sets and delta frames do not; the payload must be whole AVCC NAL units. O(NAL units).
    private func validate() throws {
        guard (0...Int(UInt16.max)).contains(width), (0...Int(UInt16.max)).contains(height),
              parameterSets.count <= Int(UInt8.max), parameterSets.allSatisfy({ $0.count <= Int(UInt16.max) }),
              keyframe == !parameterSets.isEmpty, !payload.isEmpty else { throw LinkError.malformed }
        var reader = Reader(data: payload)
        while !reader.isAtEnd {
            let length = try reader.int(4)
            guard length > 0, length <= UInt64(reader.remaining) else { throw LinkError.malformed }
            _ = try reader.take(Int(length))
        }
    }
}

private struct Reader {
    let data: Data
    private var at: Data.Index

    init(data: Data) { (self.data, at) = (data, data.startIndex) }

    var remaining: Int { data.endIndex - at }
    var isAtEnd: Bool { remaining == 0 }
    var rest: Data { data[at...] }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw LinkError.malformed }
        defer { at += count }
        return data[at..<at + count]
    }

    mutating func int(_ bytes: Int) throws -> UInt64 { try take(bytes).reduce(0) { $0 << 8 | UInt64($1) } }
}

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) { Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) } }
}

/// Video quality steps, best first. The Mac picks one from the phone's feedback and the link's drops, and tells the phone with `VideoTierChanged`.
public enum VideoTier: String, Codable, Sendable, CaseIterable { case high, medium, low }

/// Phone to Mac: the decoder lost sync or just started; send an IDR frame.
public struct KeyframeRequest: Codable, Equatable, Sendable { public init() {} }

/// Phone to Mac, every second.
public struct VideoFeedback: Codable, Equatable, Sendable {
    public var decodedFps: Double
    public var dropped: Int
    public var lateMs: Int
    public var lastSeq: UInt32

    public init(decodedFps: Double, dropped: Int, lateMs: Int, lastSeq: UInt32) { (self.decodedFps, self.dropped, self.lateMs, self.lastSeq) = (decodedFps, dropped, lateMs, lastSeq) }
}

/// Mac to phone: the stream now runs at this tier and size.
public struct VideoTierChanged: Codable, Equatable, Sendable {
    public var tier: VideoTier
    public var width: Int
    public var height: Int
    public var fps: Int

    public init(tier: VideoTier, width: Int, height: Int, fps: Int) { (self.tier, self.width, self.height, self.fps) = (tier, width, height, fps) }
}
