import Foundation
import RHome
import RPower

/// Everything the keeper keeps on disk, and the few things it reads of Rick's. It never writes `settings.json`.
struct KeeperStore: Sendable {
    struct Flags: Equatable { var phone = false, reachable = false, lid = false }
    private let home = RickHome.resolved()
    private let keychain = Keychain(service: PowerIdentity.keeperBundleID)

    /// The recorded endpoint, else where the engine would put its socket (`~/.rick/run/rick.sock`, or `rick-<uid>.sock` in the temp folder when that path is too long for `sun_path`).
    var socketPath: String {
        if let recorded = (try? String(contentsOf: home.run.appendingPathComponent("endpoint"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !recorded.isEmpty { return recorded }
        let preferred = home.run.appendingPathComponent("rick.sock").path
        return preferred.utf8.count <= 103 ? preferred : FileManager.default.temporaryDirectory.appendingPathComponent("rick-\(getuid()).sock").path
    }

    func flags() -> Flags {
        let settings = (try? JSONSerialization.jsonObject(with: Data(contentsOf: home.settings)) as? [String: Any]) ?? [:]
        return Flags(phone: settings["phone_enabled"] as? Bool ?? false, reachable: settings["stay_reachable"] as? Bool ?? true, lid: settings["lid_awake"] as? Bool ?? true)
    }

    var settingsURL: URL { home.settings }

    var settingsStamp: Date? { (try? FileManager.default.attributesOfItem(atPath: home.settings.path))?[.modificationDate] as? Date }

    /// What the Telegram link left in `run` and the Keychain; the item the app cannot delete itself.
    func erase() {
        try? keychain.delete("telegram-bot-token")
        for name in ["keeper.json", "inbox", "outbox"] { try? FileManager.default.removeItem(at: home.run.appendingPathComponent(name)) }
    }
}
