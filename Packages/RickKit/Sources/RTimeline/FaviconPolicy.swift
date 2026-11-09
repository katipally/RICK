import Foundation
import RHome

/// Decides which sites Time Travel may ask for an icon. Only a public site seen in a browser, with the setting on, and not in an app or window the
/// capture itself would skip.
public struct FaviconPolicy: Sendable, Equatable {
    public let enabled: Bool
    private let gate: PrivacyGate

    public init(settings: RickSettings, ownBundleID: String?) {
        enabled = settings.timelineSiteIcons
        gate = PrivacyGate(excluded: settings.timelineExcludedApps, sensitive: settings.sensitiveApps, ownBundleID: ownBundleID)
    }

    /// Whether the icon of a site seen in this app and window may be fetched.
    public func allows(bundleID: String, appName: String, windowTitle: String) -> Bool {
        enabled && PrivacyGate.isBrowser(bundleID) && gate.checkApp(bundleID: bundleID, name: appName) == .allow
            && gate.checkWindow(bundleID: bundleID, title: windowTitle, sensitivePane: false) == .allow
    }

    /// The site a frame shows when it was seen in a browser: nil for any other app, whose address (a web view inside it) says nothing about a site to label.
    public static func siteHost(bundleID: String, url: String?) -> String? {
        PrivacyGate.isBrowser(bundleID) ? publicHost(of: url) : nil
    }

    /// Top-level names that are reserved or only ever resolve inside a network.
    private static let privateSuffixes: Set<String> = ["local", "localhost", "localdomain", "internal", "intranet", "lan", "home", "corp", "private", "test", "example", "invalid", "onion", "arpa", "box", "workgroup"]

    /// The lowercase host of an http or https address when it names a public site, else nil. O(length of the address).
    public static func publicHost(of address: String?) -> String? {
        guard let address, let url = URL(string: address), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host()?.lowercased() else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        return isPublicName(host) ? host : nil
    }

    /// A dotted name with a letters-only top level that is not reserved. That rules out `localhost`, single-label names, IP addresses in any notation and
    /// `.local`, `.lan` and the like. Whether the name resolves to a private address is checked when it is fetched.
    public static func isPublicName(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2, let top = labels.last, !privateSuffixes.contains(String(top)),
              top.count >= 2, top.allSatisfy({ $0.isASCII && $0.isLetter }) || top.hasPrefix("xn--") else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-") && label.utf8.allSatisfy { $0 == 0x2D || (0x30...0x39).contains($0) || (0x61...0x7A).contains($0) }
        }
    }
}
