import CoreGraphics
import Foundation
import RChat
import RHome
import RTimeline

/// Putting a Time Travel frame into the composer as a picture chip, and the cloud rule that follows the picture into every later turn.
enum FrameAttachment {
    /// The frame under the Timeline's cursor, as "Ask Rick about this" found it. `image` is nil when the picture is gone or unreadable.
    struct Source {
        var id: Int64
        var time: Date
        var app: String
        var image: CGImage?
        /// Whether the picture was stored at all, so a frame that was never kept reads differently from one that would not decode.
        var stored: Bool
        /// False for a frame the privacy rules hide today.
        var allowed: Bool
    }

    enum Plan: Equatable {
        case attach(Attachment, line: String)
        /// The picture stays out. `line` is what the composer gets instead, empty when even that would point at hidden content.
        case textOnly(line: String, note: String)
        case duplicate
    }

    /// `leavesMac` says the chat is set to answer off this Mac, and `cloudAccess` is `timeline_cloud_access`. Together they keep a picture out of a chat that
    /// could never send it. A chat on Auto is decided when the message is sent, by `gate`.
    static func plan(_ frame: Source, draft: [ComposerSegment], canAttach: Bool, leavesMac: Bool, cloudAccess: Bool, encode: (CGImage, String) -> Attachment?) -> Plan {
        let named = String(localized: "Open frame \(String(frame.id)) and tell me what was on my screen.")
        guard frame.allowed else { return .textOnly(line: "", note: String(localized: "This screen is private, so Rick won’t attach it.")) }
        if draft.timelineFrames.contains(frame.id) { return .duplicate }
        let fallback = { (note: String) in Plan.textOnly(line: draft.text.contains(named) ? "" : named, note: note) }
        guard let image = frame.image else {
            let note = frame.stored ? String(localized: "Rick couldn’t read that screen’s image. Asking about its text only.") : String(localized: "That screen’s image is no longer stored. Asking about its text only.")
            return fallback(note)
        }
        guard canAttach else { return fallback(String(localized: "A picture can’t join a reply in progress. Asking by frame instead.")) }
        if leavesMac, !cloudAccess {
            return fallback(String(localized: "Time Travel screens stay on this Mac. Allow cloud models in Settings, Privacy, Time Travel to attach one here."))
        }
        let label = "\(frame.app) \(frame.time.formatted(date: .abbreviated, time: .shortened))"
        guard var attachment = encode(image, label) else { return fallback(String(localized: "Rick couldn’t read that screen’s image. Asking about its text only.")) }
        attachment.image?.timelineFrame = frame.id
        return .attach(attachment, line: String(localized: "About this screen (\(label), frame \(String(frame.id))): "))
    }

    enum Gate: Equatable {
        case allow
        /// The picture goes only after the person says yes, once for the turn.
        case ask(String)
        /// The picture is kept out of the request.
        case withhold
    }

    /// What a turn does with the frames its messages carry, given the targets it could land on off this Mac. The same rule as the timeline tools: off this Mac
    /// only with `timeline_cloud_access`, and then every time asked.
    static func gate(frames: [Int64], offMac: [String], cloudAccess: Bool) -> Gate {
        guard !frames.isEmpty, !offMac.isEmpty else { return .allow }
        guard cloudAccess else { return .withhold }
        let to = offMac.joined(separator: " or ")
        return .ask(frames.count == 1 ? String(localized: "Send Time Travel frame \(String(frames[0])), its screenshot, to \(to)?") : String(localized: "Send \(frames.count) Time Travel screenshots to \(to)?"))
    }

    /// The frames the messages carry, once each, in order. O(blocks).
    static func frames(in messages: [NeutralMessage]) -> [Int64] {
        var seen = Set<Int64>(), found: [Int64] = []
        for case .image(let source) in messages.flatMap(\.content) {
            if let id = source.timelineFrame, seen.insert(id).inserted { found.append(id) }
        }
        return found
    }

    /// The messages with each frame's picture replaced by a line saying it was kept back.
    static func withheld(_ messages: [NeutralMessage]) -> [NeutralMessage] {
        messages.map { message in
            var message = message
            message.content = message.content.map {
                if case .image(let source) = $0, source.timelineFrame != nil { .text("[A Time Travel screenshot is not shown: this chat is answered off this Mac.]") } else { $0 }
            }
            return message
        }
    }
}

extension Array where Element == ComposerSegment {
    /// The Time Travel frames attached to the draft.
    var timelineFrames: Set<Int64> {
        Set(compactMap { if case .attachment(let attachment) = $0 { attachment.image?.timelineFrame } else { nil } })
    }
}
