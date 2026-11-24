import Foundation

/// Which apps hold the microphone for a call, and which web addresses are a meeting.
enum MeetingApps {
    struct App: Equatable {
        let bundleID: String
        let name: String
        /// Voice search and dictation use a browser's microphone too, so a browser needs a second signal.
        let isBrowser: Bool
        /// What an open window of this app shows when a call is on; `.none` leaves the app to the microphone signal alone.
        var window: CallWindow = .none
    }

    /// Helper processes carry the app's id as a prefix (`com.microsoft.teams2.helper`), which `match` follows.
    static let all: [App] = [
        App(bundleID: "us.zoom.xos", name: "Zoom", isBrowser: false, window: .title(contains: ["Zoom Meeting", "Zoom Webinar"])),
        App(bundleID: "com.microsoft.teams2", name: "Teams", isBrowser: false, window: .title(contains: ["Meeting", "Call with"])),
        App(bundleID: "com.microsoft.teams", name: "Teams", isBrowser: false, window: .title(contains: ["Meeting", "Call with"])),
        App(bundleID: "com.apple.FaceTime", name: "FaceTime", isBrowser: false, window: .titleNot("FaceTime")),
        App(bundleID: "com.apple.avconferenced", name: "FaceTime", isBrowser: false),
        App(bundleID: "com.tinyspeck.slackmacgap", name: "Slack", isBrowser: false, window: .title(contains: ["Huddle"])),
        App(bundleID: "com.hnc.Discord", name: "Discord", isBrowser: false),
        App(bundleID: "com.cisco.webexmeetingsapp", name: "Webex", isBrowser: false),
        App(bundleID: "Cisco-Systems.Spark", name: "Webex", isBrowser: false),
        App(bundleID: "com.webex.meetingmanager", name: "Webex", isBrowser: false),
        App(bundleID: "co.teamport.around", name: "Around", isBrowser: false),
        App(bundleID: "com.skype.skype", name: "Skype", isBrowser: false),
        App(bundleID: "com.logmein.GoToMeeting", name: "GoToMeeting", isBrowser: false),
        App(bundleID: "net.whatsapp.WhatsApp", name: "WhatsApp", isBrowser: false),
        App(bundleID: "ru.keepcoder.Telegram", name: "Telegram", isBrowser: false),
        App(bundleID: "org.whispersystems.signal-desktop", name: "Signal", isBrowser: false),
        App(bundleID: "com.google.Chrome", name: "Chrome", isBrowser: true, window: .page),
        App(bundleID: "com.google.Chrome.canary", name: "Chrome", isBrowser: true, window: .page),
        App(bundleID: "com.apple.Safari", name: "Safari", isBrowser: true, window: .page),
        App(bundleID: "com.apple.WebKit.GPU", name: "Safari", isBrowser: true, window: .page),
        App(bundleID: "org.mozilla.firefox", name: "Firefox", isBrowser: true, window: .page),
        App(bundleID: "company.thebrowser.Browser", name: "Arc", isBrowser: true, window: .page),
        App(bundleID: "com.microsoft.edgemac", name: "Edge", isBrowser: true, window: .page),
        App(bundleID: "com.brave.Browser", name: "Brave", isBrowser: true, window: .page)
    ]

    /// The app with exactly this bundle id, for running apps (no helpers). O(1).
    static let byID = Dictionary(all.map { ($0.bundleID, $0) }, uniquingKeysWith: { first, _ in first })

    /// The app a process belongs to. O(apps).
    static func match(_ bundleID: String) -> App? {
        all.first { AudioProcesses.belongs(bundleID, to: $0.bundleID) }
    }
}

/// The one table of what a call looks like in a window, read through accessibility.
enum CallWindow: Equatable {
    case none
    /// A window title holding any of these.
    case title(contains: [String])
    /// Any titled window except the app's idle one.
    case titleNot(String)
    /// A browser window: a call address in the page, else a Meet title.
    case page

    func matches(title: String, address: () -> URL?) -> Bool {
        switch self {
        case .none: false
        case .title(let words): words.contains { title.contains($0) }
        case .titleNot(let idle): !title.isEmpty && title != idle
        case .page: title.hasPrefix("Meet - ") || (address().map(MeetingLinks.isCall) ?? false)
        }
    }
}

public enum MeetingLinks {
    /// Host suffixes and the path prefixes that make one a meeting (none listed means any path).
    private static let rules: [(host: String, paths: [String])] = [
        ("meet.google.com", []),
        ("zoom.us", ["/j", "/wc", "/my"]),
        ("zoomgov.com", ["/j", "/wc"]),
        ("teams.microsoft.com", []),
        ("teams.cloud.microsoft", []),
        ("teams.live.com", []),
        ("webex.com", ["/meet", "/join", "/j.php", "/webappng"]),
        ("whereby.com", []),
        ("gotomeet.me", []),
        ("gotomeeting.com", []),
        ("bluejeans.com", []),
        ("facetime.apple.com", ["/join"]),
        ("slack.com", ["/huddle"])
    ]

    static func isMeeting(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        let path = url.path().lowercased()
        return rules.contains { rule in
            (host == rule.host || host.hasSuffix("." + rule.host)) && (rule.paths.isEmpty || rule.paths.contains { path.hasPrefix($0) })
        }
    }

    /// Whether the page is a call in progress or being joined, which is narrower than `isMeeting`: a Meet code, a Teams join, a Zoom web client.
    static func isCall(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        let path = url.path().lowercased()
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if on("meet.google.com") { return path.split(separator: "/").first?.split(separator: "-").map(\.count) == [3, 4, 3] }
        if on("zoom.us") || on("zoomgov.com") { return path.hasPrefix("/wc/") }
        if on("teams.microsoft.com") || on("teams.cloud.microsoft") || on("teams.live.com") {
            let address = url.absoluteString.lowercased()
            return ["meetup-join", "light-meetings", "meetingjoin"].contains { address.contains($0) }
        }
        return false
    }

    /// Whether the text of an event's location or notes holds a meeting address. O(text).
    public static func hasLink(_ text: String) -> Bool {
        guard !text.isEmpty, let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return false }
        return detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { $0.url.map(isMeeting) ?? false }
    }
}

extension UpcomingEvent {
    var hasLink: Bool { MeetingLinks.hasLink(location) || MeetingLinks.hasLink(notes) }
}
