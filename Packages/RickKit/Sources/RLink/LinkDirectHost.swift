import Foundation
import Network
import os
#if os(macOS)
import AppKit
#endif

/// The Mac's side of opening a direct internet path for a phone that left an offer in iCloud. The answer goes back as soon as the Mac knows where it can be reached,
/// and the punch, the QUIC listener and the wait for the phone's stream carry on behind it.
@MainActor
final class DirectHost {
    /// Phones that can be mid-punch at once. Each holds two UDP sockets and a listener for up to `Punch.macWindow` plus `Direct.acceptWindow` seconds.
    private static let maxOpening = 4

    private static let log = Logger(subsystem: "com.katipally.rick", category: "link-direct")
    private let accept: @MainActor (NWConnection, DirectListener) -> Void
    /// A newer offer from a phone replaces its older one, so a phone that gave up and asked again never leaves a punch running. The same offer delivered twice opens nothing new.
    /// `hard` holds `Birthday.sockets` descriptors, so only one such punch runs at a time.
    private var opening: [String: (id: UUID, nonce: Data, hard: Bool, task: Task<Void, Never>)] = [:]
    /// Router port mappings from the offer that asked for one until its link or punch ends, so quitting can give them all back (a lease would lapse by itself, but leaves the port open meanwhile).
    private var mappings: [UUID: PortMapping] = [:]
    private var gathering: Set<String> = []
    /// Counts `cancel()` of every phone, so an offer that was gathering when the host stopped does not open anything after.
    private var stops = 0
    private var terminating: (any NSObjectProtocol)?

    init(accept: @escaping @MainActor (NWConnection, DirectListener) -> Void) {
        self.accept = accept
        #if os(macOS)
        terminating = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mappings.values.forEach { $0.release() } }
        }
        #endif
    }

    /// Where this Mac can be reached for `offer`, with the punch started behind it; nil when the offer is not valid, this Mac is busy, or it cannot be reached directly from the internet.
    func answer(_ offer: PunchInfo, from device: String) async -> PunchInfo? {
        guard offer.isValid, opening[device]?.nonce != offer.nonce else {
            Self.log.info("Offer declined: invalid or already answered")
            return nil
        }
        guard Set(opening.keys).union(gathering).count < Self.maxOpening || opening[device] != nil, !gathering.contains(device) else {
            Self.log.info("Offer declined: too many punches open or already gathering for this phone")
            return nil
        }
        gathering.insert(device)
        defer { gathering.remove(device) }
        guard let sockets = try? PunchSockets() else {
            Self.log.error("Offer declined: could not open punch sockets")
            return nil
        }
        let stopsBefore = stops
        async let asked = PortMapping.open(port: sockets.port)
        var found = await sockets.gather()
        let mapping = await asked
        let mappingID = UUID()
        if let mapping { mappings[mappingID] = mapping }
        var started = false
        defer { if !started { release(mappingID) } }
        if let external = mapping?.external { found.add(mapping: external) }
        let answer = PunchInfo(nonce: offer.nonce, found)
        guard !Task.isCancelled, stops == stopsBefore else {
            sockets.close()
            return nil
        }
        let plan = Birthday.plan(ours: answer, peer: offer)
        var hard = false
        if case .hard? = plan { hard = true }
        if hard, opening.contains(where: { $0.key != device && $0.value.hard }) {
            Self.log.info("Offer declined: another punch from a symmetric NAT is open")
            sockets.close()
            return nil
        }
        guard found.canPunch && (answer.reaches(offer) || found.open) || plan != nil else {
            Self.log.info("Offer declined: canPunch \(found.canPunch, privacy: .public), reaches \(answer.reaches(offer), privacy: .public), birthday \(plan != nil, privacy: .public), nat \(String(describing: found.nat), privacy: .public)")
            sockets.close()
            // A symmetric NAT with nothing to offer is still worth saying, so the phone reports this Mac's network and not a Mac that is away.
            return found.nat == .symmetric ? PunchInfo(nonce: offer.nonce, nat: .symmetric, candidates: []) : nil
        }
        started = true
        let id = UUID()
        opening[device]?.task.cancel()
        opening[device] = (id, offer.nonce, hard, Task { [weak self] in
            await self?.open(sockets, offer: offer, device: device, plan: plan, mapping: mapping.map { _ in mappingID })
            if self?.opening[device]?.id == id { self?.opening[device] = nil }
        })
        return answer
    }

    /// Ends what is in flight for one phone, or for all of them when the host stops.
    func cancel(_ device: String? = nil) {
        if device == nil { stops += 1 }
        for key in opening.keys where device == nil || key == device { opening.removeValue(forKey: key)?.task.cancel() }
    }

    /// `cancel()` for good: the host is dropped after this, so the quit observer goes too.
    func shutdown() {
        cancel()
        terminating.map(NotificationCenter.default.removeObserver)
        terminating = nil
    }

    private func release(_ mapping: UUID?) {
        mapping.flatMap { mappings.removeValue(forKey: $0) }?.release()
    }

    /// `mapping` is given back on every way out but one: once the stream is handed over, the listener's end gives it back, which is when the link closes.
    private func open(_ sockets: PunchSockets, offer: PunchInfo, device: String, plan: Birthday?, mapping: UUID?) async {
        var handedOver = false
        defer { if !handedOver { release(mapping) } }
        guard let path = await sockets.punch(offer, as: .mac, window: Punch.macWindow, birthday: plan), !Task.isCancelled,
              let listener = try? await Direct.listen(path, nonce: offer.nonce) else { return }
        guard let stream = try? await withTaskCancellationHandler(operation: { try await listener.accept() }, onCancel: { listener.cancel() }) else { return listener.cancel() }
        guard !Task.isCancelled else {
            stream.cancel()
            return listener.cancel()
        }
        handedOver = true
        listener.onCancel { [weak self] in Task { @MainActor in self?.release(mapping) } }
        accept(stream, listener)
    }
}
