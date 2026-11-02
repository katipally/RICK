import Foundation
import Network
import os
import RHome
import RLink

/// The Mac's half of the away-from-home meeting: it looks in the person's iCloud for offers from phones that are paired, answers one at a time, and hands the stream that results
/// to the same listener path the local network uses, so the phone proves itself with the same handshake and runs the same commands. It only reads iCloud while an account is signed in.
actor RelayResponder {
    private let relay: any RelayChannel
    private let store: LinkStore
    private let seams: PunchSeams
    private let adopt: @Sendable (NWConnection, @escaping @Sendable () -> Void) -> Void
    private var loop: Task<Void, Never>?
    /// Nonces already answered, so an offer iCloud hands over twice is met once. Offers expire in a minute, so a few hundred bytes of this is all it grows to.
    private var met = Set<Data>()
    private var lastFailure: String?

    init(relay: any RelayChannel, store: LinkStore, seams: PunchSeams = PunchSeams(), adopt: @escaping @Sendable (NWConnection, @escaping @Sendable () -> Void) -> Void) {
        self.relay = relay; self.store = store; self.seams = seams; self.adopt = adopt
    }

    var isRunning: Bool { loop != nil }

    func start() { loop = loop ?? Task { await run() } }

    func stop() { loop?.cancel(); loop = nil }

    private func run() async {
        while !Task.isCancelled {
            await poll()
            try? await Task.sleep(for: .seconds(Relay.pollInterval(waiting: true)))
        }
    }

    /// One look at iCloud. With no paired phone or no account it does nothing, so a Mac nobody pairs with never talks to CloudKit.
    func poll() async {
        guard !store.devices.isEmpty, await relay.account() == .available else { return }
        do {
            for case .offer(let offer) in try await relay.fetchChanges(everything: false).items { await meet(offer) }
            lastFailure = nil
        } catch {
            let why = error.localizedDescription
            if why != lastFailure { RickLog.error("The away-from-home link could not read iCloud: \(why)") }
            lastFailure = why
        }
    }

    private func meet(_ offer: RelayOffer) async {
        guard offer.macID == store.macID, store.device(offer.deviceID) != nil, met.insert(offer.info.nonce).inserted else { return }
        if met.count > 64 { met = [offer.info.nonce] }
        guard let meeting = await Rendezvous.respond(to: offer, relay: relay, seams: seams) else { return }
        adopt(meeting.connection, meeting.release)
    }
}
