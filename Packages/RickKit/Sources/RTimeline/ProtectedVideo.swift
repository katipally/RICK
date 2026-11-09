import Foundation
import RComputer

/// Streaming apps and sites render DRM video as black in a screenshot. Such a frame holds nothing, so it is dropped instead of stored.
enum ProtectedVideo {
    private static let apps: Set<String> = ["com.apple.tv", "com.apple.quicktimeplayerx", "org.videolan.vlc", "com.colliderli.iina"]
    private static let hosts = [
        "netflix.com", "disneyplus.com", "hulu.com", "primevideo.com", "max.com", "hbomax.com", "peacocktv.com", "tv.apple.com", "paramountplus.com", "crunchyroll.com"
    ]
    /// Gray (of 255) at or under which a cell counts as black. A dark-mode window sits well above it.
    private static let blackLevel: UInt8 = 8
    /// Share of the frame that must be black. Below it, a small black video among lit windows is kept.
    private static let blackShare = 0.5

    static func plays(bundleID: String, url: String?) -> Bool {
        if apps.contains(bundleID.lowercased()) { return true }
        guard let host = url.flatMap({ URL(string: $0)?.host?.lowercased() }) else { return false }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// True for a mostly black frame of a window that plays protected video. O(cells + hosts).
    static func isBlackedOut(_ signature: PixelSignature, bundleID: String, url: String?) -> Bool {
        signature.share(atMost: blackLevel) >= blackShare && plays(bundleID: bundleID, url: url)
    }
}
