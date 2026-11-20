import RHome

/// When first-run setup opens by itself: while no model is selected and setup was never finished or closed. Closing it leaves no model, and the composer then says where to pick one.
enum OnboardingPolicy {
    static func shouldShow(settings: RickSettings) -> Bool {
        !settings.onboardingCompleted && settings.model == nil
    }
}
