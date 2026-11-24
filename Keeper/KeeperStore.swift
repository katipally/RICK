import Foundation
import RHome
import RPower
import RTelegram

/// Everything the keeper keeps on disk, and the few things it reads of Rick's. It never writes `settings.json` or `telegram.json`.
struct KeeperStore: Sendable {
    struct Flags: Equatable { var telegram = false, reachable = false, lid = false }
    struct Owner { var id: Int64, chat: Int64 }

    static let tokenAccount = "telegram-bot-token"
    private let home = RickHome.resolved()
    private let keychain = Keychain(service: PowerIdentity.keeperBundleID)

    private var stateFile: URL { home.run.appendingPathComponent("keeper.json") }
    private var inbox: URL { home.run.appendingPathComponent("inbox", isDirectory: true) }
    var outbox: URL { home.run.appendingPathComponent("outbox", isDirectory: true) }

    /// The recorded endpoint, else where the engine would put its socket (`~/.rick/run/rick.sock`, or `rick-<uid>.sock` in the temp folder when that path is too long for `sun_path`).
    var socketPath: String {
        if let recorded = (try? String(contentsOf: home.run.appendingPathComponent("endpoint"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !recorded.isEmpty { return recorded }
        let preferred = home.run.appendingPathComponent("rick.sock").path
        return preferred.utf8.count <= 103 ? preferred : FileManager.default.temporaryDirectory.appendingPathComponent("rick-\(getuid()).sock").path
    }

    func token() -> String? { (try? keychain.read(Self.tokenAccount)).flatMap { $0 } }

    func save(token: String?) throws {
        if let token { try keychain.save(token, for: Self.tokenAccount, accessible: kSecAttrAccessibleAfterFirstUnlock) } else { try keychain.delete(Self.tokenAccount) }
    }

    func loadOffset() -> Int? {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as? [String: Any])?["offset"] as? Int
    }

    func save(offset: Int?) {
        guard let offset else { try? FileManager.default.removeItem(at: stateFile); return }
        do {
            try FileManager.default.createDirectory(at: home.run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONSerialization.data(withJSONObject: ["offset": offset]).write(to: stateFile, options: .atomic)
            chmod(stateFile.path, 0o600)
        } catch { RickLog.error("Could not save the Telegram offset: \(error.localizedDescription)") }
    }

    func owner() -> Owner? {
        struct Paired: Decodable { var ownerID: Int64?, chatID: Int64? }
        guard let paired = try? JSONDecoder().decode(Paired.self, from: Data(contentsOf: home.telegram)), let id = paired.ownerID, let chat = paired.chatID else { return nil }
        return Owner(id: id, chat: chat)
    }

    func flags() -> Flags {
        let settings = (try? JSONSerialization.jsonObject(with: Data(contentsOf: home.settings)) as? [String: Any]) ?? [:]
        return Flags(telegram: settings["telegram_enabled"] as? Bool ?? false, reachable: settings["stay_reachable"] as? Bool ?? false, lid: settings["lid_awake"] as? Bool ?? false)
    }

    var settingsURL: URL { home.settings }

    var settingsStamp: Date? { (try? FileManager.default.attributesOfItem(atPath: home.settings.path))?[.modificationDate] as? Date }

    /// A file for the app to read, in its own owner-only folder.
    func stage(_ data: Data, named name: String) throws -> URL {
        let clean = (name as NSString).lastPathComponent
        let folder = inbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(clean.isEmpty || clean == "." || clean == ".." ? "file" : clean)
        try data.write(to: url)
        chmod(url.path, 0o600)
        return url
    }

    /// Keychain item, offset file, and both file folders.
    func erase() {
        try? keychain.delete(Self.tokenAccount)
        for url in [stateFile, inbox, outbox] { try? FileManager.default.removeItem(at: url) }
    }
}
