import Foundation

/// How the phone reaches the Mac right now, for the chip it shows.
public enum ConnectionMode: String, Codable, Sendable {
    case nearby, direct, tailscale, offline

    public static func select(direct: Endpoint.Kind?) -> ConnectionMode {
        switch direct {
        case .lan: .nearby
        case .tailscale: .tailscale
        case .direct: .direct
        case nil: .offline
        }
    }
}

/// Waits between reconnect attempts: doubles from `base` up to `cap`, spread by `jitter` so phones do not reconnect in step.
public struct Backoff: Sendable {
    public let base: TimeInterval
    public let cap: TimeInterval
    public private(set) var attempts = 0

    public init(base: TimeInterval = 1, cap: TimeInterval = 30) {
        self.base = base
        self.cap = cap
    }

    public mutating func next(jitter: Double = .random(in: 0.8...1.2)) -> TimeInterval {
        let wait = min(cap, base * Double(1 << min(attempts, 16)))
        attempts += 1
        return wait * jitter
    }

    public mutating func reset() { attempts = 0 }
}

/// A host as typed, whose port may be left out.
public struct Address: Equatable, Sendable {
    public var host: String
    public var port: UInt16?

    /// `host`, `host:port` or `[v6]:port`.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }
        var host = trimmed
        var port: UInt16?
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            let rest = host[host.index(after: close)...]
            if rest.hasPrefix(":") { guard let p = UInt16(rest.dropFirst()), p > 0 else { return nil }; port = p }
            else if !rest.isEmpty { return nil }
            host = String(host[host.index(after: host.startIndex)..<close])
        } else if host.filter({ $0 == ":" }).count == 1, let colon = host.firstIndex(of: ":") {
            guard let p = UInt16(host[host.index(after: colon)...]), p > 0 else { return nil }
            port = p
            host = String(host[..<colon])
        }
        guard !host.isEmpty else { return nil }
        (self.host, self.port) = (host, port)
    }

    /// A typed port wins. Without one, the port the Mac was last known on: the freshest endpoint (first in `known`) for this host, else the freshest for any host, else 6768 for a Mac that never moved.
    public func endpoint(known: [Endpoint]) -> Endpoint {
        let port = port ?? known.first { $0.host == host }?.port ?? known.first?.port ?? 6768
        return Endpoint(host: host, port: port, kind: Endpoint.isTailscale(host) ? .tailscale : .lan)
    }
}

public extension Endpoint {
    /// Tailscale addresses (100.64.0.0/10 and `*.ts.net`) are marked as such, anything else is a LAN host.
    static func parse(_ text: String, known: [Endpoint] = []) -> Endpoint? {
        Address(text)?.endpoint(known: known)
    }

    fileprivate static func isTailscale(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower.hasSuffix(".ts.net") { return true }
        let octets = lower.split(separator: ".").compactMap { UInt8($0) }
        return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
    }
}

public extension [Endpoint] {
    /// Local network first (fast, free), then Tailscale; duplicates dropped, order otherwise kept.
    var inTryOrder: [Endpoint] {
        var seen = Set<String>()
        let unique = filter { seen.insert("\($0.host):\($0.port)").inserted }
        return unique.filter { $0.kind == .lan } + unique.filter { $0.kind == .tailscale }
    }
}
