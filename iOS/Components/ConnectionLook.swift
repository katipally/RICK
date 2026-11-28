import RDesign
import RPhone
import RSync
import SwiftUI

extension SyncUnavailable {
    @MainActor var explanation: String {
        switch self {
        case .noAccount: String(localized: "Sign in to iCloud in Settings to sync your chats and reach your Mac.")
        case .restricted: String(localized: "iCloud is restricted on this \(UIDevice.current.localizedModel).")
        case .couldNotDetermine: String(localized: "Rick couldn't check your iCloud account. Try again in a moment.")
        case .temporarilyUnavailable: String(localized: "iCloud is temporarily unavailable. Try again in a moment.")
        case .disabled: String(localized: "Sync is turned off.")
        }
    }
}

extension SyncModel {
    var look: StateLook {
        switch status {
        case nil: StateLook(title: String(localized: "Checking iCloud…"), symbol: "icloud", tone: .neutral)
        case .unavailable(let reason): StateLook(title: reason.explanation, symbol: "icloud.slash", tone: reason == .temporarilyUnavailable || reason == .disabled ? .neutral : .warning)
        case .idle(let date): (date ?? lastSynced) == nil
            ? StateLook(title: String(localized: "Not synced yet"), symbol: "checkmark.icloud", tone: .neutral)
            : StateLook(title: String(localized: "Synced with iCloud"), symbol: "checkmark.icloud", tone: .success)
        case .syncing: StateLook(title: String(localized: "Syncing with iCloud"), symbol: "arrow.triangle.2.circlepath.icloud", tone: .accent)
        case .offline: StateLook(title: String(localized: "Offline. Syncs when you're back online."), symbol: "icloud.slash", tone: .neutral)
        case .error: StateLook(title: String(localized: "Couldn't sync with iCloud"), symbol: "exclamationmark.icloud", tone: .error)
        }
    }
}

extension MacPresenceView {
    var look: StateLook {
        switch state {
        case .online: StateLook(title: plugged == true ? String(localized: "Online, plugged in") : String(localized: "Online"), symbol: "checkmark.circle.fill", tone: .success)
        case .onBattery: StateLook(title: String(localized: "Online, on battery"), symbol: "battery.50percent", tone: .success)
        case .lowPower: StateLook(title: String(localized: "Online, in low power mode"), symbol: "battery.25percent", tone: .warning)
        case .asleep: StateLook(title: String(localized: "Asleep"), symbol: "moon.zzz", tone: .neutral)
        case .notRunning: StateLook(title: String(localized: "Rick isn't running"), symbol: "pause.circle", tone: .neutral)
        case .unknown: StateLook(title: String(localized: "Status unknown"), symbol: "questionmark.circle", tone: .neutral)
        }
    }
}
