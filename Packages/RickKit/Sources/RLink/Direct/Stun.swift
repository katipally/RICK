import Foundation

/// A Binding request and its answer from RFC 5389, enough to learn which address and port a server sees a socket as.
public enum Stun {
    public struct Server: Sendable {
        public var host: String
        public var port: UInt16
    }

    /// Two operators, so a NAT that gives each destination its own port shows up as two different answers.
    public static let servers = [Server(host: "stun.l.google.com", port: 19302), Server(host: "stun.cloudflare.com", port: 3478)]

    private static let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
    private static let headerSize = 20
    private static let mappedAddress: UInt16 = 0x0001, xorMappedAddress: UInt16 = 0x0020

    public static func newTransaction() -> Data { Data.random(12) }

    public static func request(transaction: Data) -> Data {
        Data([0x00, 0x01, 0x00, 0x00] + cookie) + transaction
    }

    /// The address a success response for `transaction` reports, or nil for anything else: a stray packet, another transaction, an error, a malformed attribute.
    /// Prefers XOR-MAPPED-ADDRESS and takes the plain MAPPED-ADDRESS of an older server. O(attributes).
    public static func mapped(in message: Data, transaction: Data) -> HostPort? {
        let b = [UInt8](message)
        guard b.count >= headerSize, b[0] == 0x01, b[1] == 0x01, Array(b[4..<8]) == cookie, Array(b[8..<20]) == [UInt8](transaction) else { return nil }
        let end = headerSize + Int(b[2]) << 8 + Int(b[3])
        guard end <= b.count else { return nil }
        var plain: HostPort?
        var at = headerSize
        while at + 4 <= end {
            let type = UInt16(b[at]) << 8 | UInt16(b[at + 1]), length = Int(b[at + 2]) << 8 | Int(b[at + 3])
            guard at + 4 + length <= end else { return nil }
            let value = Array(b[at + 4..<at + 4 + length])
            if type == xorMappedAddress { return address(value, xor: cookie + [UInt8](transaction)) }
            if type == mappedAddress { plain = address(value, xor: []) }
            at += 4 + (length + 3) & ~3
        }
        return plain
    }

    private static func address(_ value: [UInt8], xor mask: [UInt8]) -> HostPort? {
        guard value.count >= 4 else { return nil }
        let size = value[1] == 0x01 ? 4 : value[1] == 0x02 ? 16 : 0
        guard size > 0, value.count == 4 + size else { return nil }
        let key = mask + [UInt8](repeating: 0, count: 16)
        let port = (UInt16(value[2]) << 8 | UInt16(value[3])) ^ (mask.isEmpty ? 0 : UInt16(mask[0]) << 8 | UInt16(mask[1]))
        return HostPort(octets: (0..<size).map { value[4 + $0] ^ key[$0] }, port: port)
    }
}
