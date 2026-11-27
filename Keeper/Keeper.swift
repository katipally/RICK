import Foundation
import REngineWire
import RHome
import RPower
import RTelegram

private enum KeeperError: Error, LocalizedError {
    case noToken, outsideOutbox
    var errorDescription: String? {
        switch self {
        case .noToken: "The keeper has no bot token."
        case .outsideOutbox: "The photo is not in the outbox."
        }
    }
}

/// Runs for as long as the person is logged in: polls Telegram, hands each update to Rick.app, sends what the app asks to be sent, and holds the Mac awake.
@MainActor final class Keeper {
    private static let wakeEvery: TimeInterval = 20
    private static let retryCeiling = 15
    private static let settingsFallback = 60.0

    private let store = KeeperStore()
    private let hold = AwakeHold()
    private let pushes: AsyncStream<(UInt64, KeeperPush)>
    private let pushIn: AsyncStream<(UInt64, KeeperPush)>.Continuation
    private lazy var link = KeeperClient(
        path: store.socketPath,
        onPush: { [pushIn] seq, push in pushIn.yield((seq, push)) },
        onLink: { [weak self] up in Task { @MainActor in self?.linkChanged(up) } })

    private var token: String?
    /// The next `getUpdates` offset: every update below it reached the app.
    private var offset: Int?
    private var poller: TelegramPoller?
    private var pollGeneration = 0
    private var poll = KeeperStatus.Poll.off
    /// An update the poller is about to confirm although the app never took it.
    private var unconfirmed: Int?

    private var linked = false
    private var attached = false
    private var linkGeneration = 0
    private var appEpoch: String?
    private var lastSeqDone: UInt64 = 0
    private var lastReported: KeeperStatus?
    private var lastLaunch = Date.distantPast
    private var wakeNoticeSent = false
    private var settingsWatcher: FileWatcher?
    private var settingsSeen: Date?

    init() { (pushes, pushIn) = AsyncStream.makeStream() }

    func start() {
        token = store.token()
        offset = store.loadOffset()
        hold.onChange = { [weak self] in self?.report() }
        hold.onRelease = { [weak self] text in self?.tell(owner: text) }
        hold.start()
        Task { for await (seq, push) in pushes { await handle(seq, push) } }
        Task { await link.start() }
        watchSettings()
        startPolling()
    }

    func shutdown() async {
        Task { try? await Task.sleep(for: .seconds(3)); exit(0) }
        await hold.shutdown()
        exit(0)
    }

    // MARK: Settings and status

    private func watchSettings() {
        settingsWatcher = FileWatcher(url: store.settingsURL, fallback: Self.settingsFallback) { [weak self] in Task { @MainActor in self?.settingsChanged() } }
        settingsChanged()
    }

    private func settingsChanged() {
        guard store.settingsStamp != settingsSeen else { return }
        settingsSeen = store.settingsStamp
        applySettings()
    }

    private func applySettings() {
        let flags = store.flags()
        hold.configure(armed: flags.telegram && flags.reachable && token != nil, lid: flags.lid)
    }

    private var status: KeeperStatus {
        KeeperStatus(poll: poll, hold: hold.state, lidAwake: hold.lidAwake, batteryPercent: hold.snapshot.percent, onBattery: hold.snapshot.onBattery, lowPower: hold.snapshot.lowPower)
    }

    private func report() {
        let current = status
        guard attached, current != lastReported else { return }
        lastReported = current
        Task { if (try? await link.call(.status(current))) == nil { lastReported = nil } }
    }

    private func tell(owner text: String) {
        guard let token, let chat = store.owner()?.chat else { return }
        Task { _ = try? await TelegramClient(token: token).sendMessage(chat: chat, text: text) }
    }

    // MARK: The app's socket

    private func linkChanged(_ up: Bool) {
        linked = up
        attached = false
        linkGeneration += 1
        wakeNoticeSent = false
        if up { Task { await attach(linkGeneration) } }
    }

    private func attach(_ generation: Int) async {
        while linked, generation == linkGeneration {
            if case .attached(let epoch, let appOffset)? = try? await link.call(.attach(epoch: appEpoch, ackedSeq: lastSeqDone, status: status)) {
                guard generation == linkGeneration else { return }
                if epoch != appEpoch { appEpoch = epoch; lastSeqDone = 0 }
                attached = true
                lastReported = status
                if let appOffset, appOffset > (offset ?? 0) {
                    offset = appOffset
                    store.save(offset: appOffset)
                    startPolling()
                }
                return
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    // MARK: Telegram polling

    private func startPolling() {
        pollGeneration += 1
        let generation = pollGeneration
        let old = poller
        poller = nil
        guard let token else { poll = .off; Task { await old?.stop() }; report(); return }
        let telegram = TelegramClient(token: token)
        let fresh = TelegramPoller(
            client: telegram, offset: offset,
            saveOffset: { [weak self] next in await self?.confirm(next) },
            handle: { [weak self] update in await self?.deliver(update, via: telegram) },
            report: { [weak self] state in Task { @MainActor in self?.polled(state, generation) } })
        poller = fresh
        Task {
            await old?.stop()
            if poller === fresh { await fresh.start() }
        }
    }

    private func polled(_ state: TelegramPoller.State, _ generation: Int) {
        guard generation == pollGeneration else { return }
        poll = switch state {
        case .connecting, .offline: .offline
        case .connected: .connected
        case .conflict: .conflict
        case .revoked: .unauthorized
        }
        report()
    }

    /// The poller calls this after `deliver` returns, for every update, taken or not. Only an update the app took moves the offset, so a quit or a token change mid-wait replays it.
    private func confirm(_ next: Int) {
        if next == unconfirmed { unconfirmed = nil; return }
        guard next > (offset ?? -1) else { return }
        offset = next
        store.save(offset: next)
    }

    /// Returns once the app has the update, however long it takes to wake it. Returns early only when polling is stopped.
    /// Once paired, anyone but the owner is dropped here: they never wake Rick or get a file downloaded. Unpaired, only text can carry a pairing code, so nothing is downloaded.
    private func deliver(_ update: TelegramUpdate, via telegram: TelegramClient) async {
        let owner = store.owner()
        if let owner, !update.isFrom(owner: owner.id, chat: owner.chat) { return }
        let media = if owner == nil { Media() } else { await fetch(update.message, via: telegram) }
        var wait = 1
        while !Task.isCancelled {
            if !linked {
                await wake(for: update, via: telegram)
            } else if attached {
                switch try? await link.call(.update(update, voicePath: media.voice, filePath: media.file, fileName: media.name, downloadError: media.error)) {
                case .accepted?, .duplicate?: return
                default: break
                }
            }
            do { try await Task.sleep(for: .seconds(linked && !attached ? 1 : wait)) } catch { break }
            wait = min(wait * 2, Self.retryCeiling)
        }
        unconfirmed = update.updateId + 1
    }

    private func wake(for update: TelegramUpdate, via telegram: TelegramClient) async {
        if Date.now.timeIntervalSince(lastLaunch) >= Self.wakeEvery {
            lastLaunch = .now
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-gb", PowerIdentity.appBundleID]
            try? open.run()
        }
        guard !wakeNoticeSent, let owner = store.owner(), (update.message?.from?.id ?? update.callbackQuery?.from.id) == owner.id else { return }
        wakeNoticeSent = true
        _ = try? await telegram.sendMessage(chat: owner.chat, text: "Waking Rick up.")
    }

    private struct Media { var voice: String?, file: String?, name: String?, error: String? }

    private func fetch(_ message: TelegramMessage?, via telegram: TelegramClient) async -> Media {
        guard let message else { return Media() }
        let ref: TelegramFileRef, name: String
        if let voice = message.voice { (ref, name) = (voice, "voice.ogg") }
        else if let photo = message.photo?.last { (ref, name) = (photo, "photo.jpg") }
        else if let document = message.document { (ref, name) = (document, document.fileName ?? "file") }
        else { return Media() }
        do {
            let url = try store.stage(await telegram.download(ref), named: name)
            return message.voice == nil ? Media(file: url.path, name: url.lastPathComponent) : Media(voice: url.path)
        } catch { return Media(error: error.localizedDescription) }
    }

    // MARK: Pushes from the app

    private func handle(_ seq: UInt64, _ push: KeeperPush) async {
        var messageID: Int?, failure: String?
        if seq > lastSeqDone {
            do { messageID = try await perform(push) } catch { failure = error.localizedDescription }
        }
        if await link.done(seq: seq, messageID: messageID, error: failure) { lastSeqDone = max(lastSeqDone, seq) }
    }

    private func perform(_ push: KeeperPush) async throws -> Int? {
        switch push {
        case .send(let chat, let text, let buttons, let wantsID):
            let id = try await client().sendMessage(chat: chat, text: text, buttons: buttons?.flatMap { $0 } ?? [])
            return wantsID ? id : nil
        case .edit(let chat, let id, let text): try await client().editMessage(chat: chat, id: id, text: text)
        case .typing(let chat): try await client().typing(chat: chat)
        case .photo(let chat, let path, let mediaType): try await sendPhoto(chat: chat, path: path, mediaType: mediaType)
        case .answerCallback(let id, let text): try await client().answerCallback(id, text: text)
        case .token(let value): try replace(token: value)
        case .rearm:
            hold.rearm()
            startPolling()
        case .erase: erase()
        }
        return nil
    }

    private func client() throws -> TelegramClient {
        guard let token else { throw KeeperError.noToken }
        return TelegramClient(token: token)
    }

    private func sendPhoto(chat: Int64, path: String, mediaType: String) async throws {
        // Checked before the delete is armed, so a path outside the outbox is never removed.
        guard TelegramFiles.isInside(path, folder: store.outbox) else { throw KeeperError.outsideOutbox }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        defer { try? FileManager.default.removeItem(at: url) }
        try await client().sendPhoto(chat: chat, data: Data(contentsOf: url), mediaType: mediaType)
    }

    private func replace(token value: String?) throws {
        guard value != token else { return }
        try store.save(token: value)
        token = value
        offset = nil
        store.save(offset: nil)
        startPolling()
        applySettings()
    }

    /// What `rick-keeper --erase` does, in the running keeper.
    private func erase() {
        store.erase()
        token = nil
        offset = nil
        startPolling()
        applySettings()
    }
}
