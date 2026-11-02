import Foundation
import os
import RChat
import RCore
import RHome
import RLink

/// The phone link as Rick.app runs it: the listener, the paired phones, and the alerts. It speaks to the engine only through `EngineBackend`, the same door the
/// Unix socket uses, so a phone sees the same tasks, events and approvals as the Notch and the CLI.
public final class LinkHost: Sendable {
    let server: LinkServer?
    private let store: LinkStore
    private let pusher: LinkPusher
    private let secrets: any LinkSecrets
    private let backend: any EngineBackend
    private let following = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private let relay: (any RelayChannel)?
    /// Answers phones that are away from the Mac's network. Nil unless this build carries the iCloud container, so a build without it never touches CloudKit.
    let responder: RelayResponder?

    /// `advertise` off keeps the listener off Bonjour, for tests. Without a keychain the link stays off and `doctor` says why. Phones away from the network need iCloud,
    /// which is used only when this build is signed for it.
    public convenience init(home: RickHome, backend: any EngineBackend, secrets: any LinkSecrets = KeychainSecrets(), macName: String = Host.current().localizedName ?? "Mac", advertise: Bool = true, mentions: @escaping @Sendable (String) async -> [LinkMention] = { _ in [] }, screen: (any ScreenSource)? = nil, now: @escaping @Sendable () -> Date = Date.init) {
        self.init(home: home, backend: backend, secrets: secrets, macName: macName, advertise: advertise, mentions: mentions, screen: screen, now: now, relay: Cloud.relay(), seams: PunchSeams())
    }

    init(home: RickHome, backend: any EngineBackend, secrets: any LinkSecrets, macName: String, advertise: Bool, mentions: @escaping @Sendable (String) async -> [LinkMention], screen: (any ScreenSource)?, now: @escaping @Sendable () -> Date, relay: (any RelayChannel)?, seams: PunchSeams) {
        let store = LinkStore(directory: home.root.appendingPathComponent("link", isDirectory: true))
        self.store = store; self.secrets = secrets; self.backend = backend; self.relay = relay
        let server = secrets.macIdentity().map { LinkServer(backend: backend, store: store, identity: $0, macName: macName, advertise: advertise, mentions: mentions, screen: screen, now: now) }
        self.server = server
        pusher = LinkPusher(store: store, secrets: secrets)
        responder = relay.flatMap { relay in server.map { server in RelayResponder(relay: relay, store: store, seams: seams) { server.adopt($0, release: $1) } } }
    }

    /// Listens for phones and starts alerting. Returns the port. Throws when the keychain refused the Mac's key or the port could not be bound.
    public func start(port: UInt16 = 0) async throws -> UInt16 {
        guard let server else { throw EngineError(.unavailable, "The Mac's link key could not be saved in the Keychain, so the phone link is off.") }
        let bound = try await server.start(port: port)
        await responder?.start()
        following.withLock { $0 = $0 ?? Task { [pusher, backend] in await Self.follow(backend, pusher) } }
        return bound
    }

    public func stop() {
        following.withLock { $0?.cancel(); $0 = nil }
        if let responder { Task { await responder.stop() } }
        server?.stop()
    }

    public func perform(_ action: PairAction) async throws -> Payload {
        guard let server else { throw EngineError(.unavailable, "The phone link is off: the Keychain would not keep its key.") }
        switch action {
        case .start: return .text(try server.openPairing())
        case .list:
            let online = server.connectedDevices
            return .named(store.devices.map { NamedInfo(name: $0.name, detail: "\(LinkBridge.surface($0)), \(online.contains($0.id) ? "connected" : "offline"), alerts \($0.push?.alertToken == nil ? "off" : "on")") })
        case .revoke(let id):
            let wanted = id.lowercased().replacingOccurrences(of: "phone:", with: "")
            let matches = store.devices.filter { wanted.count >= 4 && $0.id.uuidString.lowercased().hasPrefix(wanted) }
            guard matches.count == 1, let device = matches.first else { throw EngineError(matches.isEmpty ? .notFound : .usage, matches.isEmpty ? "No paired phone matches \(id). List them with: rick pair list" : "\(id) matches more than one phone. Use more of its id.") }
            server.revoke(device.id)
            return .text("Removed \(device.name). It can pair again only with a new code.")
        case .apns(let pem, let keyID, let teamID, let bundleID):
            guard APNs.isKey(pem), APNs.isIdentifier(keyID), APNs.isIdentifier(teamID), !bundleID.isEmpty else { throw EngineError(.usage, "That is not a valid .p8 key with a 10-character Key ID and Team ID, and the phone app's bundle ID.") }
            guard let data = try? JSONEncoder().encode(APNsSettings(pem: pem, keyID: keyID, teamID: teamID, bundleID: bundleID)), secrets.write(data, account: "apns") else { throw EngineError(.unavailable, "The Keychain would not keep the key.") }
            await pusher.reload()
            return .text("Saved the APNs key in the Keychain. Alerts go to phones that have registered a push token.")
        }
    }

    public func doctor() async -> [DoctorCheck] {
        let alerts = await pusher.status
        guard let server else { return [DoctorCheck("phone link", .fail, "off: the Keychain would not keep the link key"), DoctorCheck("phone alerts", .warn, alerts.text)] }
        let link: DoctorCheck
        switch server.status {
        case .listening(let port): link = DoctorCheck("phone link", .ok, "listening on port \(port); \(store.devices.count) paired, \(server.connectedDevices.count) connected")
        case .failed(let why): link = DoctorCheck("phone link", .fail, why)
        case .starting, .off: link = DoctorCheck("phone link", .warn, "not listening")
        }
        return [link, DoctorCheck("phone alerts", alerts.ok ? .ok : .warn, alerts.text), await Cloud.doctor(relay)]
    }

    private static func follow(_ backend: any EngineBackend, _ pusher: LinkPusher) async {
        while !Task.isCancelled {
            if let subscription = try? await backend.subscribe(task: nil, since: .max) {
                for await envelope in subscription.events {
                    await pusher.handle(envelope) { id in
                        guard case .task(let record)? = try? await backend.perform(.task(id: id)) else { return nil }
                        return record.origin
                    }
                }
            }
            // The engine drops a listener that falls behind; events missed meanwhile are not alerted, and a retry cannot flood.
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
