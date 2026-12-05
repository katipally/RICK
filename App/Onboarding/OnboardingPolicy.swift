import Foundation
import RHome

/// When first-run setup opens by itself: while setup was never finished or closed, and either no model is selected or a quit left setup part way. Closing it leaves no model, and the composer then says where to pick one.
enum OnboardingPolicy {
    static func shouldShow(settings: RickSettings, resuming: Bool = false) -> Bool {
        !settings.onboardingCompleted && (settings.model == nil || resuming)
    }
}

/// The step setup was on, kept across a quit or a crash, so a relaunch, such as the one Screen Recording asks for, lands on it again. Cleared when setup finishes or is closed.
/// Kept by case name, so adding a step never shifts a saved one.
enum OnboardingProgress {
    static let key = "onboardingStep"

    static func saved(in defaults: UserDefaults = .standard) -> OnboardingStep? {
        defaults.string(forKey: key).flatMap { name in OnboardingStep.allCases.first { "\($0)" == name } }
    }

    static func save(_ step: OnboardingStep?, in defaults: UserDefaults = .standard) {
        guard !TestRun.isolated else { return }
        if let step { defaults.set("\(step)", forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}
