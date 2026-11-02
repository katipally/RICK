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
    /// Connects to `mac` by its saved addresses, then by Bonjour. `secret` is a pairing code from the Mac's QR, nil for a Mac already paired.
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
        throw failure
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
