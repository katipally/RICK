import Foundation

/// The five pages of first-run setup, in order. Kept by case name, so adding a step never shifts a saved one.
enum SetupStep: String, CaseIterable {
    case welcome, brain, tryIt, mac, voice

    var title: String {
        switch self {
        case .welcome: String(localized: "Meet Rick")
        case .brain: String(localized: "Choose where Rick thinks")
        case .tryIt: String(localized: "Try it")
        case .mac: String(localized: "Your Mac")
        case .voice: String(localized: "Talk and get notified")
        }
    }

    var summary: String {
        switch self {
        case .welcome: String(localized: "Rick is an assistant on your iPhone and your Mac. Ask here, and Rick hands desktop work to your Mac.")
        case .brain: String(localized: "Pick the one model Rick uses, add its key and check that it answers. Rick never picks one for you or switches on its own.")
        case .tryIt: String(localized: "Send one message to see Rick work. It goes to your main chat.")
        case .mac: String(localized: "Optional. Rick can do work on your Mac while you ask from here.")
        case .voice: String(localized: "Both are optional, and you can change them any time in Settings.")
        }
    }
}

/// Where first-run setup stands, kept on this iPhone so a quit part way resumes on the same step.
enum SetupProgress {
    static let stepKey = "rick.setupStep"
    static let completedKey = "rick.setupCompleted"
    static let resetKey = "RickResetFirstRun"

    /// Setup opens by itself while it was never finished and either Rick cannot answer yet or a quit left it part way. Finishing it, even with every step skipped, stops it.
    static func shouldShow(canRunTurn: Bool, defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: completedKey) && (!canRunTurn || defaults.string(forKey: stepKey) != nil)
    }

    static func finish(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: completedKey)
        defaults.removeObject(forKey: stepKey)
    }

    static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: completedKey)
        defaults.removeObject(forKey: stepKey)
    }
}
