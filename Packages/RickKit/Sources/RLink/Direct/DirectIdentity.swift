import CommonCrypto
import CryptoKit
import Foundation
@preconcurrency import Security

/// The certificate one side presents for one meeting. It is made fresh, kept in memory only, and its SHA-256 fingerprint travels in the person's private iCloud records
/// (`PunchInfo.certificate`), so the other side can refuse any peer that does not hold its key. The in-stream handshake still decides who the peer is.
public struct DirectIdentity: @unchecked Sendable {
    let identity: sec_identity_t
    public let fingerprint: Data

    /// Security only builds an identity from a PKCS#12 file, so this writes one by hand: a self-signed P-256 certificate and its key.
    public init() throws {
        let key = P256.Signing.PrivateKey()
        let name = DER.sequence(DER.set(DER.sequence(DER.oid("2.5.4.3"), DER.tagged(0x0C, Array("Rick".utf8)))))
        let algorithm = DER.sequence(DER.oid("1.2.840.10045.4.3.2"))
        let now = Date()
        let body = DER.sequence(DER.tagged(0xA0, DER.integer([2])), DER.integer(Array(Data.random(8))), algorithm, name,
                                DER.sequence(DER.utc(now.addingTimeInterval(-86_400)), DER.utc(now.addingTimeInterval(7 * 86_400))), name, Array(key.publicKey.derRepresentation))
        let signature = try key.signature(for: Data(body)).derRepresentation
        let certificate = DER.sequence(body, algorithm, DER.tagged(0x03, [0] + Array(signature)))
        let shrouded = try PKCS12.shroud(Array(key.derRepresentation))
        let label = DER.set(DER.sequence(DER.oid("1.2.840.113549.1.9.21"), DER.set(DER.tagged(0x04, Array(SHA256.hash(data: key.publicKey.derRepresentation).prefix(20))))))
        let bags = DER.sequence(
            DER.sequence(DER.oid("1.2.840.113549.1.12.10.1.3"), DER.tagged(0xA0, DER.sequence(DER.oid("1.2.840.113549.1.9.22.1"), DER.tagged(0xA0, DER.tagged(0x04, certificate)))), label),
            DER.sequence(DER.oid("1.2.840.113549.1.12.10.1.2"), DER.tagged(0xA0, shrouded), label))
        let safe = DER.sequence(DER.sequence(DER.oid("1.2.840.113549.1.7.1"), DER.tagged(0xA0, DER.tagged(0x04, bags))))
        let file = DER.sequence(DER.integer([3]), DER.sequence(DER.oid("1.2.840.113549.1.7.1"), DER.tagged(0xA0, DER.tagged(0x04, safe))), PKCS12.mac(of: safe))
        var items: CFArray?
        guard SecPKCS12Import(Data(file) as CFData, [kSecImportExportPassphrase as String: PKCS12.password, kSecImportToMemoryOnly as String: true] as CFDictionary, &items) == errSecSuccess,
              let imported = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String], let made = sec_identity_create(imported as! SecIdentity) else { throw DirectError.identity }
        identity = made
        fingerprint = Data(SHA256.hash(data: Data(certificate)))
    }

    /// Whether the leaf certificate the peer presented is the one this fingerprint names.
    static func matches(_ metadata: sec_protocol_metadata_t, _ fingerprint: Data) -> Bool {
        var leaf: Data?
        sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            if leaf == nil { leaf = SecCertificateCopyData(sec_certificate_copy_ref(certificate).takeRetainedValue()) as Data }
        }
        return leaf.map { Data(SHA256.hash(data: $0)) == fingerprint } ?? false
    }
}

/// What one side of a stream presents and what it demands of the other: its own identity, and the fingerprint the peer's certificate must have.
public struct DirectTrust: Sendable {
    public let identity: DirectIdentity
    public let peer: Data
    public init(identity: DirectIdentity, peer: Data) { (self.identity, self.peer) = (identity, peer) }
}

/// Just enough DER to write a certificate and a PKCS#12 file.
private enum DER {
    static func length(_ count: Int) -> [UInt8] {
        guard count >= 0x80 else { return [UInt8(count)] }
        let bytes = withUnsafeBytes(of: count.bigEndian) { Array($0.drop { $0 == 0 }) }
        return [0x80 | UInt8(bytes.count)] + bytes
    }
    static func tagged(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] { [tag] + length(body.count) + body }
    static func sequence(_ parts: [UInt8]...) -> [UInt8] { tagged(0x30, parts.flatMap { $0 }) }
    static func set(_ parts: [UInt8]...) -> [UInt8] { tagged(0x31, parts.flatMap { $0 }) }
    static func integer(_ value: [UInt8]) -> [UInt8] { tagged(0x02, value.first.map { $0 & 0x80 != 0 } == true ? [0] + value : value) }

    static func oid(_ text: String) -> [UInt8] {
        let numbers = text.split(separator: ".").compactMap { Int($0) }
        let rest = numbers.dropFirst(2).flatMap { number -> [UInt8] in
            var chunks = [UInt8(number & 0x7F)], rest = number >> 7
            while rest > 0 { chunks.insert(UInt8(rest & 0x7F) | 0x80, at: 0); rest >>= 7 }
            return chunks
        }
        return tagged(0x06, [UInt8(numbers[0] * 40 + numbers[1])] + rest)
    }

    static func utc(_ date: Date) -> [UInt8] {
        tagged(0x17, Array(date.formatted(Date.VerbatimFormatStyle(format: "\(year: .twoDigits)\(month: .twoDigits)\(day: .twoDigits)\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)Z",
                                                                  locale: Locale(identifier: "en_US_POSIX"), timeZone: TimeZone(identifier: "UTC")!, calendar: Calendar(identifier: .gregorian))).utf8))
    }
}

/// The PKCS#12 pieces Security insists on. It rejects a plain key and a file without a MAC, so the key is encrypted and the file authenticated under a fixed password:
/// both are only the container's shape, since the file never leaves memory. The algorithms are the ones the format names (3DES, SHA-1) and nothing here protects a secret by them.
private enum PKCS12 {
    static let password = "rick"
    private static let iterations = 2048

    /// RFC 7292 appendix B.2 with SHA-1: `size` bytes for purpose `id` (1 key, 2 IV, 3 MAC). O(size x iterations).
    private static func derive(_ id: UInt8, salt: [UInt8], size: Int) -> [UInt8] {
        let block = 64
        func stretch(_ bytes: [UInt8]) -> [UInt8] { bytes.isEmpty ? [] : (0..<(bytes.count + block - 1) / block * block).map { bytes[$0 % bytes.count] } }
        let utf16: [UInt8] = password.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] } + [0, 0]
        var input = stretch(salt) + stretch(utf16), derived: [UInt8] = []
        while derived.count < size {
            var hash = Array(Insecure.SHA1.hash(data: [UInt8](repeating: id, count: block) + input))
            for _ in 1..<iterations { hash = Array(Insecure.SHA1.hash(data: hash)) }
            derived += hash
            let adder = stretch(hash).prefix(block)
            input = stride(from: 0, to: input.count, by: block).flatMap { start -> [UInt8] in
                var carry = 1
                var chunk = Array(input[start..<start + block])
                for index in (0..<block).reversed() { let sum = Int(chunk[index]) + Int(adder[adder.startIndex + index]) + carry; chunk[index] = UInt8(sum & 0xFF); carry = sum >> 8 }
                return chunk
            }
        }
        return Array(derived.prefix(size))
    }

    /// A PKCS#8 key as an `EncryptedPrivateKeyInfo` under pbeWithSHAAnd3-KeyTripleDES-CBC.
    static func shroud(_ key: [UInt8]) throws -> [UInt8] {
        let salt = Array(Data.random(8)), secret = derive(1, salt: salt, size: 24), iv = derive(2, salt: salt, size: 8)
        var sealed = [UInt8](repeating: 0, count: key.count + 8), count = 0
        guard CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithm3DES), CCOptions(kCCOptionPKCS7Padding), secret, secret.count, iv, key, key.count, &sealed, sealed.count, &count) == kCCSuccess else { throw DirectError.identity }
        return DER.sequence(DER.sequence(DER.oid("1.2.840.113549.1.12.1.3"), DER.sequence(DER.tagged(0x04, salt), DER.integer([0x08, 0x00]))), DER.tagged(0x04, Array(sealed.prefix(count))))
    }

    /// The `MacData` over the authenticated safe.
    static func mac(of safe: [UInt8]) -> [UInt8] {
        let salt = Array(Data.random(8))
        let code = Array(HMAC<Insecure.SHA1>.authenticationCode(for: safe, using: SymmetricKey(data: derive(3, salt: salt, size: 20))))
        return DER.sequence(DER.sequence(DER.sequence(DER.oid("1.3.14.3.2.26"), [0x05, 0x00]), DER.tagged(0x04, code)), DER.tagged(0x04, salt), DER.integer([0x08, 0x00]))
    }
}
