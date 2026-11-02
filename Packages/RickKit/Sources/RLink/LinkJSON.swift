import Foundation

/// Bumped on any change a peer of another version could misread. A hello with a different version is refused.
public let protocolVersion = 1

/// The JSON every link message and relay record uses, with ISO 8601 dates, the same as the engine socket.
public enum LinkJSON {
    private static var encoder: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = .sortedKeys; return e }
    private static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }

    public static func encode(_ value: some Encodable) throws -> Data { try encoder.encode(value) }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try decoder.decode(type, from: data) } catch { throw LinkError.malformed }
    }
}
