/// Bundle IDs several parts of Rick must agree on. Sets hold lowercased IDs, so a lookup is `contains(id.lowercased())`, O(1).
enum KnownApps {
    static let finder = "com.apple.finder"
    static let dock = "com.apple.dock"

    /// Chromium browsers Rick can launch with a debugging port, in the order it prefers them. Beta and canary builds are other bundle ids and are never used.
    static let launchableChromium = ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "org.chromium.Chromium"]

    static let browsers: Set<String> = Set(launchableChromium.map { $0.lowercased() }).union([
        "com.apple.safari", "com.apple.safaritechnologypreview", "company.thebrowser.browser", "org.mozilla.firefox", "com.operasoftware.opera", "com.vivaldi.vivaldi"
    ])

    /// Apps whose text is a pseudo-terminal, so what is typed into them runs as a command.
    static let terminals: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty",
        "dev.warp.warp-stable", "com.github.wez.wezterm", "co.zeit.hyper", "com.raphaelamorim.rio", "org.tabby"
    ]
}
