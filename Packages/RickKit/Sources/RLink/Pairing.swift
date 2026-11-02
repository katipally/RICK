import Foundation

public struct PairedDevice: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var publicKey: Data
    public var created: Date
    /// What Apple's push service needs to reach this phone, as it last reported it over its link; nil until it has.
    public var push: PushRegistration?

    public init(id: UUID, name: String, publicKey: Data, created: Date, push: PushRegistration? = nil) {
        (self.id, self.name, self.publicKey, self.created, self.push) = (id, name, publicKey, created, push)
    }
}

/// How Apple's push service reaches one phone. Tokens are hex; the phone says which Apple host they belong to, since a development-signed build gets sandbox tokens.
public struct PushRegistration: Codable, Equatable, Sendable {
    public enum Token: Sendable { case alert, liveActivity, start }

    public var alertToken: String?
    public var liveActivityToken: String?
    /// The device's push-to-start token, which lets the Mac begin a Live Activity while the app is closed and none runs.
    public var startToken: String?
    public var sandbox: Bool
    /// Whether the phone lets the app show notifications; nil from a phone that does not say, which is taken as yes.
    public var allowed: Bool?
    /// When the phone made this report, so a report that arrives late over iCloud never replaces a newer one.
    public var updatedAt: Date?

    public init(alertToken: String? = nil, liveActivityToken: String? = nil, startToken: String? = nil, sandbox: Bool, allowed: Bool? = nil, updatedAt: Date? = nil) {
        (self.alertToken, self.liveActivityToken, self.startToken, self.sandbox, self.allowed, self.updatedAt) = (alertToken, liveActivityToken, startToken, sandbox, allowed, updatedAt)
    }

    /// A phone that has switched notifications off is kept even with no token, so the Mac can say so.
    public var isEmpty: Bool { alertToken == nil && liveActivityToken == nil && startToken == nil && allowed != false }
}

/// Where a phone can reach the Mac.
public struct Endpoint: Codable, Equatable, Sendable {
    /// `direct` is the internet path the punch opens (`Direct`). It is never stored, published or put in a pairing code, only reported as the kind of a live link.
    public enum Kind: String, Codable, Sendable { case lan, tailscale, direct }
    public var host: String
    public var port: UInt16
    public var kind: Kind

    public init(host: String, port: UInt16, kind: Kind) {
        self.host = host
        self.port = port
        self.kind = kind
    }
}

/// The Mac's list of phones allowed in. Few entries, so lookups are linear.
public struct DeviceBook: Codable, Equatable, Sendable {
    public let macID: UUID
    public private(set) var devices: [PairedDevice]

    public init(macID: UUID = UUID(), devices: [PairedDevice] = []) {
        self.macID = macID
        self.devices = devices
    }

    public func device(_ id: UUID) -> PairedDevice? { devices.first { $0.id == id } }

    /// Adds a phone, or renames one that re-pairs with the same key. A known id with a different key is refused: it would let anyone with a pairing code take over a phone's place.
    @discardableResult
    public mutating func register(id: UUID, name: String, publicKey: Data, now: Date = Date()) -> PairedDevice? {
        if let index = devices.firstIndex(where: { $0.id == id }) {
            guard devices[index].publicKey == publicKey else { return nil }
            devices[index].name = name
            return devices[index]
        }
        let device = PairedDevice(id: id, name: name, publicKey: publicKey, created: now)
        devices.append(device)
        return device
    }

    public mutating func rename(_ id: UUID, to name: String) {
        if let index = devices.firstIndex(where: { $0.id == id }) { devices[index].name = name }
    }

    /// Keeps what a phone reported. A phone that pairs again keeps its key and gets a new id, so its older ids lose their tokens and Apple is never asked to reach one phone twice. O(n).
    public mutating func setPush(_ id: UUID, to push: PushRegistration?) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        let key = devices[index].publicKey
        for other in devices.indices where devices[other].publicKey == key { devices[other].push = other == index && push?.isEmpty == false ? push : nil }
    }

    /// Applies what a phone reported at `time` unless a newer report is kept. The same content as the kept report changes nothing. O(n). Returns whether the book changed.
    @discardableResult
    public mutating func report(_ id: UUID, _ push: PushRegistration, at time: Date) -> Bool {
        guard let current = device(id) else { return false }
        if let kept = current.push?.updatedAt, kept > time { return false }
        var kept = current.push, next: PushRegistration? = push.isEmpty ? nil : push
        kept?.updatedAt = nil
        next?.updatedAt = nil
        guard kept != next else { return false }
        next?.updatedAt = time
        setPush(id, to: next)
        return true
    }

    /// Drops a token Apple said is gone, unless the phone has reported a newer one since.
    public mutating func clearPush(_ token: PushRegistration.Token, of id: UUID, ifToken old: String) {
        guard let index = devices.firstIndex(where: { $0.id == id }), var push = devices[index].push else { return }
        switch token {
        case .alert where push.alertToken == old: push.alertToken = nil
        case .liveActivity where push.liveActivityToken == old: push.liveActivityToken = nil
        case .start where push.startToken == old: push.startToken = nil
        default: return
        }
        devices[index].push = push.isEmpty ? nil : push
    }

    public mutating func revoke(_ id: UUID) { devices.removeAll { $0.id == id } }
}

/// A one-time secret the Mac shows (as a QR code or text) so a first meeting can be authenticated. It dies after `lifetime`, after
/// `attempts` wrong tries, or on first success.
public struct PairingOffer: Sendable {
    public static let lifetime: TimeInterval = 300
    public static let attempts = 5

    public let secret: Data
    public let expires: Date
    public private(set) var failures = 0

    public init(now: Date = Date()) {
        secret = Data.random(32)
        expires = now.addingTimeInterval(Self.lifetime)
    }

    public func isOpen(at now: Date = Date()) -> Bool { now < expires && failures < Self.attempts }

    public mutating func recordFailure() { failures += 1 }
}

/// What the QR code carries: enough for a phone to find the Mac, know its key, and prove it scanned the code. It travels as the link
/// `rick://pair/<base64url>`, so the iPhone camera can open it too. The bytes are the format version, the Mac id (16), its public key (32),
/// the secret (32), the expiry in seconds (4, big endian), then any number of address records: the kind (1: 0 local network, 1 Tailscale),
/// an IPv4 address (4) and the port (2). The Mac's name comes from the connection; Bonjour finds the Mac where the local address is stale or blocked.
public struct PairingPayload: Equatable, Sendable {
    public static let linkPrefix = "rick://pair/"
    private static let fixedSize = 85
    private static let recordSize = 7
    private static let kinds: [Endpoint.Kind] = [.lan, .tailscale]

    public var version = protocolVersion
    public var macID: UUID
    public var macPublicKey: Data
    public var endpoints: [Endpoint]
    public var secret: Data
    public var expires: Date

    public init(macID: UUID, macPublicKey: Data, endpoints: [Endpoint], offer: PairingOffer) {
        self.macID = macID
        self.macPublicKey = macPublicKey
        self.endpoints = endpoints
        secret = offer.secret
        expires = offer.expires
    }

    public var link: String {
        var bytes = Data([UInt8(truncatingIfNeeded: version)])
        bytes += withUnsafeBytes(of: macID.uuid) { Data($0) }
        bytes += macPublicKey
        bytes += secret
        bytes += withUnsafeBytes(of: UInt32(clamping: Int(expires.timeIntervalSince1970)).bigEndian) { Data($0) }
        for endpoint in endpoints {
            guard let octets = Self.octets(endpoint.host), let kind = Self.kinds.firstIndex(of: endpoint.kind) else { continue }
            bytes += [UInt8(kind)] + octets
            bytes += withUnsafeBytes(of: endpoint.port.bigEndian) { Data($0) }
        }
        return Self.linkPrefix + bytes.base64URL
    }

    /// Whether `text` starts like a pairing code.
    public static func looksLike(_ text: String) -> Bool { text.range(of: linkPrefix, options: [.anchored, .caseInsensitive]) != nil }

    public init(text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = text.range(of: Self.linkPrefix, options: [.anchored, .caseInsensitive]) else { throw LinkError.malformed }
        try self.init(bytes: text[range.upperBound...])
    }

    private init(bytes encoded: Substring) throws {
        guard let bytes = Data(base64URL: String(encoded)), bytes.count >= Self.fixedSize, (bytes.count - Self.fixedSize) % Self.recordSize == 0 else { throw LinkError.malformed }
        guard Int(bytes[bytes.startIndex]) == protocolVersion else { throw LinkError.unsupportedVersion }
        let b = Array(bytes)
        macID = UUID(uuid: (b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15], b[16]))
        macPublicKey = Data(b[17..<49])
        secret = Data(b[49..<81])
        expires = Date(timeIntervalSince1970: TimeInterval(b[81..<85].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }))
        endpoints = stride(from: Self.fixedSize, to: b.count, by: Self.recordSize).compactMap { start in
            guard Self.kinds.indices.contains(Int(b[start])) else { return nil }
            return Endpoint(host: b[start + 1..<start + 5].map(String.init).joined(separator: "."), port: UInt16(b[start + 5]) << 8 | UInt16(b[start + 6]), kind: Self.kinds[Int(b[start])])
        }
    }

    private static func octets(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        return parts.count == 4 && !parts.contains(nil) ? parts.compactMap { $0 } : nil
    }
}

private extension Data {
    var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }

    init?(base64URL text: String) {
        var b64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        self.init(base64Encoded: b64)
    }
}
