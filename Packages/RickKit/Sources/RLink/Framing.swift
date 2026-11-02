import Foundation

/// Length-prefixed frames: a 4-byte big-endian length, then that many bytes.
public enum Framing {
    /// Before the handshake finishes only small hellos are legitimate, so a stranger cannot make the Mac buffer much.
    public static let handshakeLimit = 4 << 10
    public static let limit = 4 << 20

    public static func encode(_ payload: Data) -> Data {
        var out = Data(capacity: 4 + payload.count)
        out.append(contentsOf: withUnsafeBytes(of: UInt32(payload.count).bigEndian, Array.init))
        out.append(payload)
        return out
    }
}

/// Splits a byte stream back into frames. O(bytes in), and never holds more than `maxLength` + 4 bytes of an unfinished frame.
public struct FrameDecoder: Sendable {
    public var maxLength: Int
    private var buffer = Data()

    public init(maxLength: Int = Framing.handshakeLimit) { self.maxLength = maxLength }

    /// Frames completed by `data`. Throws `.oversized` as soon as a header announces more than `maxLength`.
    public mutating func push(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var frames: [Data] = []
        var offset = buffer.startIndex
        while buffer.endIndex - offset >= 4 {
            let length = buffer[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            guard length <= maxLength else { throw LinkError.oversized }
            guard buffer.endIndex - offset - 4 >= length else { break }
            frames.append(buffer[offset + 4..<offset + 4 + length])
            offset += 4 + length
        }
        buffer = Data(buffer[offset...])
        return frames
    }
}
