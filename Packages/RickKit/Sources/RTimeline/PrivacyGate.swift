import Foundation
import RComputer

/// Decides whether a window may be remembered. It fails closed: a browser or System Settings window whose title cannot be read is skipped.
struct PrivacyGate: Sendable, Equatable {
    enum Verdict: Equatable {
        case allow
        /// The reason the span is recorded as a gap.
        case skip(String)
    }

    var excluded: Set<String>
    var sensitive: [String]
    var ownBundleID: String?

    init(excluded: [String], sensitive: [String], ownBundleID: String?) {
        self.excluded = Set(excluded.map { $0.lowercased() })
        self.sensitive = sensitive
        self.ownBundleID = ownBundleID?.lowercased()
    }

    /// Bundle IDs handed to ScreenCaptureKit, so these apps are cut out of the pixels even when they sit beside the focused window.
    var hiddenApps: [String] { Array(excluded) + sensitive }

    /// The app alone, checked before anything is read from it.
    func checkApp(bundleID: String, name: String) -> Verdict {
        let id = bundleID.lowercased()
        if id == ownBundleID || excluded.contains(id) || SensitiveApps.covers(bundleID: bundleID, name: name, extra: sensitive) { return .skip("excluded") }
        return .allow
    }

    /// The window, once its title is known. `title` is nil when the app would not say.
    func checkWindow(bundleID: String, title: String?, sensitivePane: Bool) -> Verdict {
        if sensitivePane || SensitiveApps.hidesWindow(bundleID: bundleID, title: title) { return .skip("excluded") }
        let browser = Self.isBrowser(bundleID)
        guard let title else { return browser ? .skip("excluded") : .allow }
        return Self.isPrivate(title: title, browser: browser) ? .skip("excluded") : .allow
    }

    /// Whether a window must be cut out of the pixels even when it is not focused: private, a privacy pane of System Settings, or a browser or
    /// System Settings window whose title cannot be read.
    func hidesWindow(bundleID: String, title: String?) -> Bool { checkWindow(bundleID: bundleID, title: title, sensitivePane: false) != .allow }

    /// Bundle ID prefixes of browser families, so betas, nightlies and forks of a known browser are covered without being listed one by one.
    private static let browserFamilies = [
        "com.apple.safari", "com.google.chrome", "org.chromium.", "com.microsoft.edgemac", "com.brave.browser", "org.mozilla.", "company.thebrowser.",
        "com.operasoftware.", "com.vivaldi.", "com.kagi.kagimacos", "com.duckduckgo.macos.browser", "org.torproject.", "app.zen-browser.", "com.sigmaos."
    ]

    static func isBrowser(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return browserFamilies.contains { id.hasPrefix($0) }
    }

    /// Phrases that mean a private window wherever they appear.
    private static let strongMarkers = [
        "incognito", "inprivate", "private browsing", "private window", "navigation privee", "fenetre privee", "navegacion privada", "navegacao privada",
        "navegacao anonima", "janela anonima", "ventana de incognito", "navigazione privata", "finestra privata", "privates fenster", "privates surfen",
        "inkognito", "prive venster", "privenavigatie", "privat surfning", "приватн", "инкогнито", "无痕", "無痕", "隐身", "隱私瀏覽", "隐私浏览", "プライベートブラウズ",
        "プライベートウィンドウ", "シークレット", "비공개 브라우징", "시크릿"
    ]
    /// Bare words that mark a private window only in a browser, where "Notes (Private)" is far likelier a window mode than a document name.
    private static let browserMarkers = ["privat", "prive", "privad", "비공개"]

    /// True when `title` names a private browsing window. Case and accents are ignored. O(title length * markers).
    static func isPrivate(title: String, browser: Bool) -> Bool {
        let folded = title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        if strongMarkers.contains(where: folded.contains) { return true }
        return browser && browserMarkers.contains(where: folded.contains)
    }
}
