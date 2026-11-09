import Foundation

/// Which apps hold the microphone for a call, and which web addresses are a meeting.
enum MeetingApps {
    struct App: Equatable {
        let bundleID: String
        let name: String
        /// Voice search and dictation use a browser's microphone too, so a browser needs a second signal.
        let isBrowser: Bool
    }

    /// Helper processes carry the app's id as a prefix (`com.microsoft.teams2.helper`), which `match` follows.
    static let all: [App] = [
        App(bundleID: "us.zoom.xos", name: "Zoom", isBrowser: false),
        App(bundleID: "com.microsoft.teams2", name: "Teams", isBrowser: false),
        App(bundleID: "com.microsoft.teams", name: "Teams", isBrowser: false),
        App(bundleID: "com.apple.FaceTime", name: "FaceTime", isBrowser: false),
        App(bundleID: "com.apple.avconferenced", name: "FaceTime", isBrowser: false),
        App(bundleID: "com.tinyspeck.slackmacgap", name: "Slack", isBrowser: false),
        App(bundleID: "com.hnc.Discord", name: "Discord", isBrowser: false),
        App(bundleID: "com.cisco.webexmeetingsapp", name: "Webex", isBrowser: false),
        App(bundleID: "Cisco-Systems.Spark", name: "Webex", isBrowser: false),
        App(bundleID: "com.webex.meetingmanager", name: "Webex", isBrowser: false),
        App(bundleID: "com.skype.skype", name: "Skype", isBrowser: false),
        App(bundleID: "com.logmein.GoToMeeting", name: "GoToMeeting", isBrowser: false),
        App(bundleID: "net.whatsapp.WhatsApp", name: "WhatsApp", isBrowser: false),
        App(bundleID: "ru.keepcoder.Telegram", name: "Telegram", isBrowser: false),
        App(bundleID: "org.whispersystems.signal-desktop", name: "Signal", isBrowser: false),
        App(bundleID: "com.google.Chrome", name: "Chrome", isBrowser: true),
        App(bundleID: "com.google.Chrome.canary", name: "Chrome", isBrowser: true),
        App(bundleID: "com.apple.Safari", name: "Safari", isBrowser: true),
        App(bundleID: "com.apple.WebKit.GPU", name: "Safari", isBrowser: true),
        App(bundleID: "org.mozilla.firefox", name: "Firefox", isBrowser: true),
        App(bundleID: "company.thebrowser.Browser", name: "Arc", isBrowser: true),
        App(bundleID: "com.microsoft.edgemac", name: "Edge", isBrowser: true),
        App(bundleID: "com.brave.Browser", name: "Brave", isBrowser: true)
    ]

    /// The app a process belongs to. O(apps).
    static func match(_ bundleID: String) -> App? {
        all.first { AudioProcesses.belongs(bundleID, to: $0.bundleID) }
    }
}

enum MeetingLinks {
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

    /// Whether the text of an event's location or notes holds a meeting address. O(text).
    static func hasLink(_ text: String) -> Bool {
        guard !text.isEmpty, let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return false }
        return detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { $0.url.map(isMeeting) ?? false }
    }
}

extension UpcomingEvent {
    var hasLink: Bool { MeetingLinks.hasLink(location) || MeetingLinks.hasLink(notes) }
}
