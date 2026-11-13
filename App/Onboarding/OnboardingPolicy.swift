import RHome

/// When first-run setup opens by itself. It is for a fresh install: anyone who finished it, picked a provider or has chatted already knows their way around.
enum OnboardingPolicy {
    static func shouldShow(settings: RickSettings, hasKey: Bool, hasSessions: Bool) -> Bool {
        !settings.onboardingCompleted && !usesProvider(settings, hasKey: hasKey) && !hasSessions
    }

    /// A route other than this Mac, a provider the person agreed to send data to, or a saved key.
    private static func usesProvider(_ settings: RickSettings, hasKey: Bool) -> Bool {
        settings.modelChain.contains { $0 != "local" } || !settings.cloudConsent.isEmpty || hasKey
    }
}
