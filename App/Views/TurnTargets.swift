import AppKit
import RChat
import RStore
import UniformTypeIdentifiers

/// What an assistant turn shows. Details off keeps the answer: text, cards and pictures, without steps, notes or provenance.
enum TurnDetail {
    static let key = "rick.showDetails"

    /// Parts on screen. A running step belongs to the pill, and finished steps are details.
    static func shownParts(_ parts: [ReplyPart], details: Bool) -> Int {
        parts.count { part in
            guard case .tool(let step) = part else { return true }
            return details && step.status != .running
        }
    }

    /// A failure with nothing else to read stays visible so the turn is never blank, and so does a reply the person cut short. Other early endings are details.
    static func showsEndNote(_ end: ReplyEnd?, shown: Int, details: Bool) -> Bool {
        switch end {
        case .failed, .unavailable: details || shown == 0
        case .limited, .stopped, .interrupted: true
        case .cutOff: details
        case .complete, nil: false
        }
    }
}

/// Links, files and apps a turn mentions, for its right-click menu.
enum TurnTargets {
    struct Target: Equatable {
        enum Kind { case link, app, file }
        let kind: Kind
        let url: URL
        let name: String
    }

    /// Most targets offered per kind, so a long reply cannot grow the menu without bound.
    static let limit = 3

    /// O(total characters) for links and tokens, plus one stat per path-shaped token until the file and app slots fill.
    static func find(in strings: [String]) -> [Target] {
        var found: [Target] = []
        var seen = Set<String>()
        var counts: [Target.Kind: Int] = [:]

        func add(_ kind: Target.Kind, _ url: URL) {
            guard counts[kind, default: 0] < limit, seen.insert(url.isFileURL ? url.path : url.absoluteString).inserted else { return }
            counts[kind, default: 0] += 1
            let name = switch kind {
            case .link: url.host() ?? url.absoluteString
            case .app: url.deletingPathExtension().lastPathComponent
            case .file: url.lastPathComponent
            }
            found.append(Target(kind: kind, url: url, name: name))
        }

        func addPath(_ raw: String) {
            let path = (raw as NSString).expandingTildeInPath
            guard path.count > 1, !path.hasPrefix("//"), counts[.file, default: 0] < limit || counts[.app, default: 0] < limit,
                  FileManager.default.fileExists(atPath: path) else { return }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            add(url.pathExtension == "app" ? .app : .file, url)
        }

        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let separators: Set<Character> = ["\"", "'", "`", "(", ")", "[", "]", "<", ">", "{", "}", ",", ";", "="]
        for string in strings {
            for match in detector?.matches(in: string, range: NSRange(string.startIndex..., in: string)) ?? [] {
                // Bare words such as main.py or Calculator.app read as domains, so only an explicit scheme counts.
                guard let url = match.url, let range = Range(match.range, in: string) else { continue }
                let written = string[range].lowercased()
                if written.hasPrefix("file://") { addPath(url.path) }
                else if written.hasPrefix("http://") || written.hasPrefix("https://") { add(.link, url) }
            }
            for token in string.split(whereSeparator: { $0.isWhitespace || separators.contains($0) }) where token.hasPrefix("/") || token.hasPrefix("~/") {
                var path = token
                while let last = path.last, ".:!?".contains(last) { path.removeLast() }
                addPath(String(path))
            }
        }
        return found
    }
}

/// The pictures a turn made that are still on disk, and what its right-click menu does with them.
enum TurnPictures {
    /// In reply order, once each, at most `TurnTargets.limit`. A picture whose file is gone has nothing to act on.
    static func files(in parts: [ReplyPart], store: AttachmentStore?) -> [URL] {
        var found: [URL] = []
        for case .image(let source) in parts {
            guard found.count < TurnTargets.limit, let url = store?.url(for: source)?.standardizedFileURL, !found.contains(url),
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            found.append(url)
        }
        return found
    }

    static func copy(_ file: URL) {
        guard let image = NSImage(contentsOf: file) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    @MainActor static func save(_ file: URL, host: NotchViewModel?) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Rick image." + file.pathExtension
        panel.allowedContentTypes = UTType(filenameExtension: file.pathExtension).map { [$0] } ?? []
        panel.present(holding: host) { response in
            guard response == .OK, let destination = panel.url, destination != file else { return }
            do {
                // The panel has already asked about replacing an existing file.
                if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                try FileManager.default.copyItem(at: file, to: destination)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }
}
