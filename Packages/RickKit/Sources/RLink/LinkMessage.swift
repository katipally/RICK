import Foundation

/// Length-prefixed frames: a 4-byte big-endian length, then that many bytes.
enum Frame {
    /// Before the handshake finishes only small hellos are legitimate, so a stranger cannot make the Mac buffer much.
    static let handshakeLimit = 4 << 10
    static let limit = 4 << 20

    static func encode(_ payload: Data) -> Data {
        var out = Data(capacity: 4 + payload.count)
        out.append(contentsOf: withUnsafeBytes(of: UInt32(payload.count).bigEndian, Array.init))
        out.append(payload)
        return out
    }
}

/// Splits a byte stream back into frames. Amortized O(bytes in), and never holds more than `maxLength` + 4 bytes of an unfinished frame.
struct FrameDecoder: Sendable {
    var maxLength: Int
    private var buffer = Data()
    /// Bytes at the front of `buffer` already returned as frames. They are dropped only once they are the larger part, so a read costs what it brought in and not what is waiting.
    private var consumed = 0

    init(maxLength: Int = Frame.handshakeLimit) { self.maxLength = maxLength }

    /// Frames completed by `data`. Throws `.oversized` as soon as a header announces more than `maxLength`.
    mutating func push(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var frames: [Data] = []
        while buffer.count - consumed >= 4 {
            let at = buffer.startIndex + consumed
            let length = buffer[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            guard length <= maxLength else { throw LinkError.oversized }
            guard buffer.count - consumed - 4 >= length else { break }
            frames.append(Data(buffer[at + 4..<at + 4 + length]))
            consumed += 4 + length
        }
        if consumed == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            consumed = 0
        } else if consumed > buffer.count / 2 {
            buffer.removeFirst(consumed)
            consumed = 0
        }
        return frames
    }
}

enum Wire {
    static func encode(_ value: some Encodable) throws -> Data { try JSONEncoder().encode(value) }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw LinkError.malformed }
    }
}

/// A message for whatever sits on top of the link. `kind` names it and `body` is its JSON; a receiver ignores a kind it does not know, so later phases add kinds without a version bump.
public struct LinkControl: Codable, Equatable, Sendable {
    public var kind: String
    public var body: Data

    /// Sync records for the peer to apply, ahead of iCloud. The link hands the body to `onSync` and not to `onControl`.
    public static let syncKind = "sync"

    public init(kind: String, body: Data) { (self.kind, self.body) = (kind, body) }

    public init(kind: String, _ value: some Encodable) throws { self.init(kind: kind, body: try Wire.encode(value)) }

    public func decode<T: Decodable>(_ type: T.Type) throws -> T { try Wire.decode(type, from: body) }
}

struct Hello: Codable, Equatable, Sendable { var version: Int }
struct HelloAck: Codable, Equatable, Sendable { var macID: String; var macName: String; var version: Int }

/// What travels sealed on the reliable lane. Video rides it as `.media`, whose bytes are binary (see `MediaFrame`); a QUIC datagram lane would be its own transport beside this, not a change to these cases.
enum LinkMessage: Equatable, Sendable {
    case hello(Hello)
    case helloAck(HelloAck)
    case ping(UInt64)
    case pong(UInt64)
    case control(LinkControl)
    case media(MediaFrame)

    /// Media starts with `MediaFrame.tag`; every other case is JSON, which starts with `{`.
    func wire() throws -> Data {
        switch self {
        case .hello(let hello): try Wire.encode(Json.hello(hello))
        case .helloAck(let ack): try Wire.encode(Json.helloAck(ack))
        case .ping(let n): try Wire.encode(Json.ping(n))
        case .pong(let n): try Wire.encode(Json.pong(n))
        case .control(let control): try Wire.encode(Json.control(control))
        case .media(let frame): try frame.wire()
        }
    }

    init(wire: Data) throws {
        if wire.first == MediaFrame.tag { self = .media(try MediaFrame(wire: wire)); return }
        switch try Wire.decode(Json.self, from: wire) {
        case .hello(let hello): self = .hello(hello)
        case .helloAck(let ack): self = .helloAck(ack)
        case .ping(let n): self = .ping(n)
        case .pong(let n): self = .pong(n)
        case .control(let control): self = .control(control)
        }
    }

    private enum Json: Codable {
        case hello(Hello), helloAck(HelloAck), ping(UInt64), pong(UInt64), control(LinkControl)
    }
}

/// How the phone reaches the Mac right now.
public enum LinkKind: String, Codable, Sendable { case nearby, direct, tailnet }

public enum LinkState: Equatable, Sendable {
    case offline
    case nearby
    case direct
    case tailnet
}
