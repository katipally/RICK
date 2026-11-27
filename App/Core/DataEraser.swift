import Foundation
import RHome
import RModels
import RTools

extension RickCore {
    /// Stops everything that writes to the data folder, closes the database, deletes the folder's contents (which holds telegram.json), the Telegram bot token and, when asked, the API keys in the Keychain.
    /// Throws before stopping anything when the folder is not one Rick will empty. Returns what could not be deleted; empty means all of it went.
    /// Afterwards this copy of Rick has no database, so the caller restarts or quits.
    func eraseAllData(includingKeys: Bool) async throws -> [String] {
        try DataWipe.validate(home)
        RickLog.notice("Deleting all Rick data")
        for work in quiescers { await work() }
        await KeeperControl.unregister()
        var problems = [String]()
        if let reason = await KeeperControl.erase() { problems.append(String(localized: "Keeper: \(reason)")) }
        await LidHelperControl.unregister()
        approvals.cancelAll()
        await mcp.closeAll()
        await toolSystem.browser?.close()
        do { try await database.close() } catch { RickLog.error("Could not close the database before deleting it: \(error.localizedDescription)") }
        let folder = home, legacy = RickHome.legacyDirectory
        problems += try await Task.detached(priority: .userInitiated) { try DataWipe.erase(folder, legacy: legacy).failures }.value
        do { try await SpotlightIndex.shared.removeAll() } catch { problems.append(String(localized: "Spotlight: \(error.localizedDescription)")) }
        do { try TelegramConfig.keychain.delete(TelegramConfig.tokenAccount) } catch { problems.append(String(localized: "Telegram token: \(error.localizedDescription)")) }
        if includingKeys {
            do { try await forgetAllKeys() } catch { problems.append(String(localized: "API keys: \(error.localizedDescription)")) }
            do { try TavilySearch.forget() } catch { problems.append(String(localized: "Search key: \(error.localizedDescription)")) }
        }
        return problems
    }
}

enum AppRestart {
    /// Starts a helper that opens this app again once this process has exited. False when the helper could not start, and the caller says to open Rick by hand.
    static func afterExit() -> Bool {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", #"while kill -0 "$0" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open "$1""#, String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path]
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do { try helper.run(); return true } catch { return false }
    }
}
