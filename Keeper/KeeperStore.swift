import Foundation
import RHome

/// Everything the keeper keeps on disk, and the few things it reads of Rick's. It never writes `settings.json`.
struct KeeperStore: Sendable {
    struct Flags: Equatable { var reachable = true, lid = true, alwaysOn = false }
    private let home = RickHome.resolved()

    /// The recorded endpoint, else where the engine would put its socket (`~/.rick/run/rick.sock`, or `rick-<uid>.sock` in the temp folder when that path is too long for `sun_path`).
    var socketPath: String {
        if let recorded = (try? String(contentsOf: home.run.appendingPathComponent("endpoint"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !recorded.isEmpty { return recorded }
        let preferred = home.run.appendingPathComponent("rick.sock").path
        return preferred.utf8.count <= 103 ? preferred : FileManager.default.temporaryDirectory.appendingPathComponent("rick-\(getuid()).sock").path
    }

    func flags() -> Flags {
        let settings = (try? JSONSerialization.jsonObject(with: Data(contentsOf: home.settings)) as? [String: Any]) ?? [:]
        return Flags(reachable: settings["stay_reachable"] as? Bool ?? true, lid: settings["lid_awake"] as? Bool ?? true, alwaysOn: settings["always_on"] as? Bool ?? false)
    }

    var settingsURL: URL { home.settings }

    var settingsStamp: Date? { (try? FileManager.default.attributesOfItem(atPath: home.settings.path))?[.modificationDate] as? Date }
}
