import Foundation
import RHome

/// Deletes what the removed Telegram link left on the Mac, once: the bot token in both Keychain items and `telegram.json`.
/// The keeper holds its own copy of the token, so it deletes that itself. A keeper the iPhone link does not need is unregistered.
enum TelegramLeftovers {
    private static let doneKey = "telegramLeftoversRemoved"

    @concurrent static func removeOnce(home: RickHome, keeperWanted: Bool) async {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        var failed = false
        do { try Keychain(service: "com.katipally.rick.telegram").delete("telegram-bot-token") } catch {
            failed = true
            RickLog.error("Could not delete the old Telegram token: \(RickLog.kind(error), privacy: .public)")
        }
        do { try FileManager.default.removeItem(at: home.root.appendingPathComponent("telegram.json")) } catch CocoaError.fileNoSuchFile {} catch {
            failed = true
            RickLog.error("Could not delete telegram.json: \(RickLog.kind(error), privacy: .public)")
        }
        if let reason = await KeeperControl.erase() {
            failed = true
            RickLog.error("The keeper could not delete the old Telegram token: \(reason)")
        }
        if !keeperWanted, KeeperControl.isRegistered { await KeeperControl.unregister() }
        if !failed { defaults.set(true, forKey: doneKey) }
    }
}
