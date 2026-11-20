/// Bundle IDs several parts of Rick must agree on. Sets hold lowercased IDs, so a lookup is `contains(id.lowercased())`, O(1).
enum KnownApps {
    static let finder = "com.apple.finder"
    static let dock = "com.apple.dock"

    /// The system agents that draw permission, security and sign-in dialogs: UserNotificationCenter (the privacy prompts), SecurityAgent (authorization), universalAccessAuthWarn (Accessibility),
    /// CoreServicesUIAgent (Gatekeeper and installer prompts) and LocalAuthentication's UIAgent (Touch ID and password sheets). Read from the Info.plists of macOS 27.
    static let permissionPrompts: Set<String> = [
        "com.apple.usernotificationcenter", "com.apple.securityagent", "com.apple.accessibility.universalaccessauthwarn", "com.apple.coreservices.uiagent", "com.apple.localauthentication.uiagent"
    ]

    /// System agents that take the front for a prompt (a permission dialog, a notification, the sign-in screen) and are never the app the person is working in.
    static let systemUI: Set<String> = permissionPrompts.union([
        "com.apple.notificationcenterui", "com.apple.controlcenter", "com.apple.loginwindow", dock, "com.apple.systemuiserver", "com.apple.accessibility.universalaccessd"
    ])

    /// Chromium browsers Rick can launch with a debugging port, in the order it prefers them. Beta and canary builds are other bundle ids and are never used.
    static let launchableChromium = ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "org.chromium.Chromium"]

    static let browsers: Set<String> = Set(launchableChromium.map { $0.lowercased() }).union([
        "com.apple.safari", "com.apple.safaritechnologypreview", "company.thebrowser.browser", "org.mozilla.firefox", "com.operasoftware.opera", "com.vivaldi.vivaldi"
    ])

    /// Apps that drop keys at the burst rate and are typed into at a person's pace instead. Empty until one is measured to need it.
    static let slowTypers: Set<String> = []

    /// Apps whose text is a pseudo-terminal, so what is typed into them runs as a command.
    static let terminals: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty",
        "dev.warp.warp-stable", "com.github.wez.wezterm", "co.zeit.hyper", "com.raphaelamorim.rio", "org.tabby"
    ]
}
