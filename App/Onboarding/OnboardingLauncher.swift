import Foundation

/// Where "Set Up Rick" from the menu and Settings goes: the notch shows setup in place of its tabs. The menu is live while Rick is still starting, so a request before the notch exists waits.
@MainActor
final class OnboardingLauncher {
    static let shared = OnboardingLauncher()
    private var begin: (() -> Void)?
    private var showWhenAttached = false

    func attach(begin: @escaping () -> Void) {
        self.begin = begin
        if showWhenAttached { showWhenAttached = false; begin() }
    }

    func show() {
        guard let begin else { showWhenAttached = true; return }
        begin()
    }
}
