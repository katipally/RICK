import Foundation
import Observation
import REngine
import RHome
import RTelegram

/// Rick's end of the keeper link. The keeper (`rick-keeper`) polls Telegram and holds the Mac awake even while Rick is not running; this hub carries the app's pushes to it and the keeper's updates back.
/// Every push gets a sequence number and waits in a ring until the keeper says it finished it, so a dropped link or a restarted keeper loses nothing the ring still holds.
@MainActor @Observable
final class KeeperHub: KeeperEndpoint {
    struct Completion: Equatable { var messageID: Int?, error: String? }
    private struct Item { let seq: UInt64, push: KeeperPush, at: Date }

    static let ringLimit = 200
    static let ringAge: TimeInterval = 30 * 60

    /// Names this run of the app. A keeper that last talked to another epoch has acked nothing of this one.
    let epoch = UUID().uuidString
    /// What the keeper last reported, or nil while no keeper is linked.
    private(set) var status: KeeperStatus?
    var isLinked: Bool { status != nil }

    @ObservationIgnored weak var telegram: TelegramService?
    /// Writes one push to the keeper's connection; false when none is linked. The engine server supplies it.
    @ObservationIgnored var sender: @Sendable (UInt64, KeeperPush) -> Bool = { _, _ in false }
    /// Called when the link or the keeper's status changed.
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored var now: () -> Date = { .now }
    @ObservationIgnored private var seq: UInt64 = 0
    @ObservationIgnored private var ring: [Item] = []
    @ObservationIgnored private var waiters: [UInt64: CheckedContinuation<Completion?, Never>] = [:]
    /// False from an attach until its reply is on the wire, so the replay cannot overtake the reply that tells the keeper which epoch it is in.
    @ObservationIgnored private var attached = false

    // MARK: pushing

    /// Queues one push and sends it when the keeper is attached. Returns its sequence number.
    @discardableResult
    func push(_ push: KeeperPush) -> UInt64 {
        seq += 1
        if case .token = push { discard { if case .token = $0.push { true } else { false } } }
        ring.append(Item(seq: seq, push: push, at: now()))
        trim()
        if attached { _ = sender(seq, push) }
        return seq
    }

    /// What the keeper reported for push `seq`, or nil when it did not finish within `limit` or fell out of the ring.
    func completion(of seq: UInt64, within limit: Duration) async -> Completion? {
        guard ring.contains(where: { $0.seq == seq }) else { return nil }
        return await withCheckedContinuation { continuation in
            waiters[seq] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                self?.resolve(seq, nil)
            }
        }
    }

    /// The id of the message the push sent, or nil when it did not go.
    func sendAwaitingID(chat: Int64, text: String, buttons: [ChatButton]) async -> Int? {
        await completion(of: push(.send(chat: chat, text: text, buttons: buttons.isEmpty ? nil : [buttons], wantsID: true)), within: .seconds(15))?.messageID
    }

    /// Releases the link, so a stopped app answers the keeper's next attach as a new one.
    func stop() {
        attached = false
        status = nil
        for seq in Array(waiters.keys) { resolve(seq, nil) }
        onChange()
    }

    private func resolve(_ seq: UInt64, _ result: Completion?) { waiters.removeValue(forKey: seq)?.resume(returning: result) }

    /// A token or an erase is kept however long the keeper is gone; everything else is stale after `ringAge`, and the oldest goes past `ringLimit`.
    private func trim() {
        let cutoff = now().addingTimeInterval(-Self.ringAge)
        discard { $0.at < cutoff && !Self.keepsForever($0) }
        while ring.count > Self.ringLimit, let oldest = ring.firstIndex(where: { !Self.keepsForever($0) }) { drop(ring.remove(at: oldest)) }
    }

    private static func keepsForever(_ item: Item) -> Bool {
        switch item.push { case .token, .erase: true; default: false }
    }

    private func discard(where match: (Item) -> Bool) {
        let gone = ring.filter(match)
        ring.removeAll(where: match)
        gone.forEach(drop)
    }

    /// An item that will not be sent: its waiter is released and an outbox file nobody will collect is removed.
    private func drop(_ item: Item) {
        resolve(item.seq, nil)
        if case .photo(_, let path, _) = item.push { try? FileManager.default.removeItem(atPath: path) }
    }

    // MARK: the keeper's calls

    func keeperCall(_ call: KeeperCall) async throws -> KeeperReply {
        switch call {
        case .attach(let epoch, let acked, let reported):
            attached = false
            if epoch == self.epoch { discard { $0.seq <= acked } }
            update(reported)
            return .attached(epoch: self.epoch, appOffset: telegram?.offset)
        case .update(let update, let voice, let file, let name, let failure):
            guard let telegram else { throw EngineError(.unavailable, "Rick is not taking Telegram messages.") }
            return try await telegram.keeperUpdate(update, inbound: .init(voice: voice, file: file, name: name, failure: failure))
        case .done(let seq, let messageID, let error):
            if let error { RickLog.error("Keeper could not finish push \(seq): \(error)") }
            if let index = ring.firstIndex(where: { $0.seq == seq }) { ring.remove(at: index) }
            resolve(seq, Completion(messageID: messageID, error: error))
            return .ok
        case .status(let reported):
            update(reported)
            return .ok
        }
    }

    /// Runs after an attach's reply was written: the pushes the keeper has not finished follow it, in order.
    func keeperAnswered(_ call: KeeperCall) async {
        guard case .attach = call else { return }
        attached = true
        for item in ring { if !sender(item.seq, item.push) { break } }
        telegram?.keeperAttached()
    }

    func keeperDropped() async {
        attached = false
        status = nil
        onChange()
    }

    private func update(_ reported: KeeperStatus) {
        guard status != reported else { return }
        status = reported
        onChange()
    }
}

extension KeeperStatus {
    var isHolding: Bool { if case .holding = hold { true } else { false } }

    /// One line on how the awake hold stands, for Settings, or nil when the hold is off.
    var holdLine: String? {
        switch hold {
        case .holding(let since): since.map { String(localized: "Holding since \($0.formatted(date: .omitted, time: .shortened))") } ?? String(localized: "Holding")
        case .released(.battery): batteryPercent.map { String(localized: "Paused: battery \($0)%") } ?? String(localized: "Paused: battery low")
        case .released(.lowPower): String(localized: "Paused: Low Power Mode")
        case .released(.timer): String(localized: "Paused: 8 hour limit")
        case .released(.off): nil
        }
    }
}
