import AppKit
import Intents
import RHome
import RMeetings

/// Where the nudge engine reads the real world: meetings, fullscreen apps, the notch, the composer and macOS Focus.
@MainActor
enum ProactiveLive {
    static func environment(core: RickCore, chat: ChatStore, voice: VoiceController?, manager: NotchScreenManager) -> ProactiveEnvironment {
        var environment = ProactiveEnvironment()
        environment.inMeeting = { [weak core] in
            guard let meetings = core?.meetings else { return false }
            if case .recording = meetings.state { return true }
            return meetings.prompt != nil
        }
        environment.fullscreen = { NSApp.currentSystemPresentationOptions.contains(.fullScreen) }
        environment.notchOpen = { [weak manager] in manager?.isNotchOpen ?? false }
        // Typing in the composer needs the notch open, which is its own suppression; a draft left behind must not hold nudges back.
        environment.typing = { [weak chat, weak voice] in chat?.phase == .responding || voice?.isActive == true }
        environment.focus = { focusIsOn }
        environment.pillVisible = { [weak manager] in !(manager?.needsBanner ?? true) }
        return environment
    }

    /// Read only once the person allowed it; macOS tells nothing otherwise, and Rick then treats Focus as off.
    private static var focusIsOn: Bool { focusAllowed && INFocusStatusCenter.default.focusStatus.isFocused == true }

    /// Seconds the Focus authorization is trusted before the next tick asks macOS again. A grant or revoke shows within this long.
    private static let focusAuthorizationTTL: TimeInterval = 20
    private static var focusAuthorization: (allowed: Bool, checked: Date)?

    static var focusAllowed: Bool {
        let now = Date.now
        if let cached = focusAuthorization, now.timeIntervalSince(cached.checked) < focusAuthorizationTTL { return cached.allowed }
        let allowed = INFocusStatusCenter.default.authorizationStatus == .authorized
        focusAuthorization = (allowed, now)
        return allowed
    }

    /// Asks macOS whether Rick may see that a Focus is on. Called when the person turns "Stay quiet during a Focus" on, never unprompted.
    static func requestFocusAccess() {
        guard INFocusStatusCenter.default.authorizationStatus == .notDetermined else { return }
        INFocusStatusCenter.default.requestAuthorization { _ in }
    }
}
