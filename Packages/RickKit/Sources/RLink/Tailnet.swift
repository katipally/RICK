import Foundation
import Network

/// Tailscale only has to make the Mac reachable: the link's own handshake authenticates both ends, so a tailnet address is dialed like any other.
enum Tailnet {
    /// 100.64.0.0/10, the shared range Tailscale hands out, or fd7a:115c:a1e0::/48.
    static func contains(_ octets: [UInt8]) -> Bool {
        switch octets.count {
        case 4: octets[0] == 100 && octets[1] & 0xC0 == 64
        case 16: octets.starts(with: [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0])
        default: false
        }
    }

    static func contains(_ endpoint: NWEndpoint?) -> Bool {
        guard case .hostPort(let host, _)? = endpoint else { return false }
        switch host {
        case .ipv4(let address): return contains(Array(address.rawValue))
        case .ipv6(let address): return contains(Array(address.rawValue))
        default: return false
        }
    }

    /// This device's tailnet address, IPv4 before IPv6, from the tunnel interfaces that are up. O(interfaces).
    static func address() -> [UInt8]? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var found: [[UInt8]] = []
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, entry.pointee.ifa_flags & UInt32(IFF_UP) != 0, String(cString: entry.pointee.ifa_name).hasPrefix("utun") else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET: found.append(address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } })
            case AF_INET6: found.append(address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } })
            default: break
            }
        }
        return found.filter(contains).min { $0.count < $1.count }
    }
}
