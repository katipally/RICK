import Darwin
import Foundation
import Security

/// Decides whether the process on the other end of a connected socket may talk to the engine. It runs before a single byte is read.
public struct PeerPolicy: Sendable {
    public let description: String
    private let check: @Sendable (Int32) -> Bool

    public init(description: String, check: @escaping @Sendable (Int32) -> Bool) { self.description = description; self.check = check }
    public func allows(_ fd: Int32) -> Bool { check(fd) }

    public static let denyAll = PeerPolicy(description: "every client is refused") { _ in false }

    /// Same user, and a code signature that satisfies `requirement`. The audit token names the exact process, so a pid reused after exit cannot pass.
    public static func requirement(_ text: String, description: String) -> PeerPolicy {
        var valid: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &valid) == errSecSuccess else { return .denyAll }
        return PeerPolicy(description: description) { fd in
            var compiled: SecRequirement?
            guard SecRequirementCreateWithString(text as CFString, [], &compiled) == errSecSuccess, let compiled else { return false }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(), let token = peerToken(fd) else { return false }
            var guest: SecCode?
            guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: token] as CFDictionary, [], &guest) == errSecSuccess, let guest else { return false }
            return SecCodeCheckValidity(guest, [], compiled) == errSecSuccess
        }
    }

    public static let unsignedBuild = "unsigned or ad-hoc build: every client is refused. Sign Rick with your team, or use a signed build."

    /// Peers signed by this process's own team with one of `identifiers`. An unsigned or ad-hoc build has no team, so it refuses everyone.
    /// `@concurrent`: reading the team verifies the signature chain, which Security refuses to do on the main thread.
    @concurrent public static func sameTeam(identifiers: [String]) async -> PeerPolicy {
        guard let team = ownTeam() else { return PeerPolicy(description: unsignedBuild) { _ in false } }
        let ids = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        return requirement("anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and (\(ids))", description: "team \(team)")
    }

    /// Only the signing identifier, so a test process signed ad hoc can be accepted or refused by name.
    public static func identifier(_ identifier: String) -> PeerPolicy { requirement("identifier \"\(identifier)\"", description: "identifier \(identifier)") }

    public static func ownIdentifier() -> String? { ownSigning()?[kSecCodeInfoIdentifier as String] as? String }

    static func ownTeam() -> String? { ownSigning()?[kSecCodeInfoTeamIdentifier as String] as? String }

    private static func ownSigning() -> [String: Any]? {
        var code: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return info as? [String: Any]
    }

    private static func peerToken(_ fd: Int32) -> Data? {
        var token = audit_token_t(), size = socklen_t(MemoryLayout<audit_token_t>.size)
        // LOCAL_PEERTOKEN is 0x006 and not exported to Swift.
        guard getsockopt(fd, SOL_LOCAL, 0x006, &token, &size) == 0 else { return nil }
        return withUnsafeBytes(of: &token) { Data($0) }
    }
}
