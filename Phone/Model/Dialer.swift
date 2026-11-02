import Foundation
import Network
import RCore
import RLink
import UIKit

/// The phone's end of one link, as the model uses it. `LinkClient` is the real one.
protocol MacLink: Sendable {
    var macName: String { get }
    var frames: AsyncStream<ScreenFrame> { get }
    var ends: AsyncStream<ScreenState> { get }
    func request(_ command: LinkCommand) async throws -> LinkReply
    func subscribe(task: TaskID?, since: UInt64) async throws -> LinkStream
    func close()
}

extension LinkClient: MacLink {}

struct Dialed: Sendable {
    let link: any MacLink
    let endpoint: Endpoint
}

protocol MacDialer: Sendable {
    /// Connects to `mac` by its saved addresses, then by Bonjour, then once through iCloud when it is set up. `secret` is a pairing code from the Mac's QR, nil for a Mac already paired.
    func dial(_ mac: PairedMac, identity: Identity, secret: Data?) async throws -> Dialed
}

struct LiveDialer: MacDialer {
    /// Each saved address gets a short turn, since a stale one on another network should not hold up Bonjour.
    static let perAddress: Duration = .seconds(4)

    func dial(_ mac: PairedMac, identity: Identity, secret: Data?) async throws -> Dialed {
        var failure: Error = LinkClientError.unreachable("No address is known for this Mac.")
        func attempt(_ endpoint: Endpoint) async throws -> Dialed? {
            do {
                let link = try await LinkClient.connect(to: endpoint, device: identity, deviceID: mac.deviceID, name: UIDevice.current.name, macPublicKey: mac.publicKey, pairingSecret: secret, timeout: Self.perAddress)
                return Dialed(link: link, endpoint: endpoint)
            } catch let error as LinkClientError {
                if case .rejected = error { throw error }
                failure = error
                return nil
            }
        }
        for endpoint in mac.endpoints.inTryOrder { if let dialed = try await attempt(endpoint) { return dialed } }
        if let found = await Bonjour.find(mac.macID), !mac.endpoints.contains(found), let dialed = try await attempt(found) { return dialed }
        if secret == nil, let dialed = try await meet(mac, identity: identity) { return dialed }
        throw failure
    }

    /// One meeting through iCloud, for a Mac that is not on this network. Nil when this build has no iCloud, nobody is signed in, or the Mac did not answer in time.
    private func meet(_ mac: PairedMac, identity: Identity) async throws -> Dialed? {
        guard ICloud.isConfigured else { return nil }
        let relay = CloudRelay(containerID: Relay.containerID)
        guard await relay.account() == .available, let meeting = await Rendezvous.dial(relay: relay, macID: mac.macID, deviceID: mac.deviceID) else { return nil }
        do {
            let link = try await LinkClient.connect(over: meeting.connection, device: identity, deviceID: mac.deviceID, name: UIDevice.current.name, macPublicKey: mac.publicKey, timeout: Self.perAddress)
            return Dialed(link: link, endpoint: Endpoint(host: meeting.remote.host, port: meeting.remote.port, kind: .direct))
        } catch let error as LinkClientError {
            meeting.release()
            if case .rejected = error { throw error }
            return nil
        }
    }
}

enum ICloud {
    /// Whether this build carries the CloudKit container, which has to be known before touching CloudKit because it traps without it. iOS has no public call that reads
    /// the app's own entitlements, so this asks the kernel for the signature's copy. An unsigned build has none, and stays on the local network.
    static var isConfigured: Bool { configured(by: ownEntitlements()) }

    static func configured(by entitlements: [String: Any]?) -> Bool {
        (entitlements?["com.apple.developer.icloud-services"] as? [String])?.contains("CloudKit") == true
            && (entitlements?["com.apple.developer.icloud-container-identifiers"] as? [String])?.contains(Relay.containerID) == true
    }

    @_silgen_name("csops") private static func csops(_ pid: pid_t, _ operation: UInt32, _ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int32

    /// `CS_OPS_ENTITLEMENTS_BLOB`: an 8-byte header (magic, big-endian length, which includes the header) then the entitlements plist. The first call, with only room for the header, learns the length.
    private static func ownEntitlements() -> [String: Any]? {
        var header = [UInt8](repeating: 0, count: 8)
        _ = csops(getpid(), 7, &header, header.count)
        let length = header[4..<8].reduce(0) { $0 << 8 | Int($1) }
        guard length > 8, length < 1 << 20 else { return nil }
        var blob = [UInt8](repeating: 0, count: length)
        guard csops(getpid(), 7, &blob, length) == 0 else { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data(blob.dropFirst(8)), format: nil)) as? [String: Any]
    }
}

enum Bonjour {
    /// The address of the Mac whose `_rick._tcp` record carries `macID`, or nil if none shows up in `window`. A first look can need the Local Network prompt answered, so the window is generous.
    static func find(_ macID: UUID, window: Duration = .seconds(5)) async -> Endpoint? {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_rick._tcp", domain: nil), using: .tcp)
        let service: NWEndpoint? = await withCheckedContinuation { found in
            let once = Once(found)
            browser.browseResultsChangedHandler = { results, _ in
                for result in results {
                    if case .bonjour(let txt) = result.metadata, txt["id"]?.lowercased() == macID.uuidString.lowercased() { once.resume(result.endpoint) }
                }
            }
            browser.stateUpdateHandler = { if case .failed = $0 { once.resume(nil) } }
            browser.start(queue: .global())
            Task { try? await Task.sleep(for: window); once.resume(nil) }
        }
        browser.cancel()
        guard let service else { return nil }
        return await resolve(service)
    }

    /// Bonjour names a service, not an address, so it is connected once and the path says where it landed.
    private static func resolve(_ service: NWEndpoint) async -> Endpoint? {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: service, using: parameters)
        let landed: NWEndpoint? = await withCheckedContinuation { done in
            let once = Once(done)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(connection.currentPath?.remoteEndpoint)
                case .failed, .cancelled: once.resume(nil)
                default: break
                }
            }
            connection.start(queue: .global())
            Task { try? await Task.sleep(for: .seconds(4)); once.resume(nil) }
        }
        connection.cancel()
        guard case .hostPort(let host, let port)? = landed, case .ipv4(let address) = host else { return nil }
        return Endpoint(host: "\(address)".split(separator: "%").first.map(String.init) ?? "\(address)", port: port.rawValue, kind: .lan)
    }
}

/// Resumes a continuation the first time it is told to and ignores every later call.
private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }
    func resume(_ value: T?) { lock.withLock { let c = continuation; continuation = nil; return c }?.resume(returning: value) }
}
