import RChat

/// One piece of a draft or a sent message, in the order it was typed.
enum ComposerSegment: Equatable {
    case text(String)
    case attachment(Attachment)
    case mention(Mention)

    /// What the model reads: typed text, then images and file text as attachments are sent, then mentions as their own text.
    /// Adjacent text merges and only the outer whitespace of the whole message is trimmed.
    static func blocks(from draft: [ComposerSegment]) -> [ContentBlock] {
        var parts = draft.normalized
        if case .text(let text)? = parts.first { parts[0] = .text(String(text.drop(while: \.isWhitespace))) }
        if case .text(var text)? = parts.last {
            while text.last?.isWhitespace == true { text.removeLast() }
            parts[parts.count - 1] = .text(text)
        }
        return parts.flatMap { segment -> [ContentBlock] in
            switch segment {
            case .text(let text): return text.isEmpty ? [] : [ContentBlock.text(text)]
            case .mention(let mention): return [.mention(mention)]
            case .attachment(let attachment):
                var blocks: [ContentBlock] = []
                if var image = attachment.image { image.name = attachment.filename; blocks.append(.image(image)) }
                if let text = attachment.text { blocks.append(.text(AttachedFile.block(name: attachment.filename, text: text))) }
                return blocks
            }
        }
    }

    /// The reverse, for showing a saved message: an image or file text becomes an attachment chip, other kinds are not shown.
    /// An image saved before names existed shows as "Image".
    static func segments(from content: [ContentBlock]) -> [ComposerSegment] {
        content.compactMap {
            switch $0 {
            case .text(let text): AttachedFile.split(text).map { .attachment(Attachment(filename: $0.name, text: $0.text)) } ?? .text(text)
            case .image(let source): .attachment(Attachment(filename: source.name ?? "Image", image: source))
            case .mention(let mention): .mention(mention)
            default: nil
            }
        }
    }

    /// Text as typed and each chip as its label, for Copy and previews. The model never reads this; `blocks(from:)` is what it reads.
    static func labelText(of segments: [ComposerSegment]) -> String {
        segments.map {
            switch $0 {
            case .text(let text): text
            case .attachment(let attachment): attachment.filename
            case .mention(let mention): mention.name
            }
        }.joined()
    }

    var isChip: Bool { if case .text = self { false } else { true } }
    var isImage: Bool { if case .attachment(let attachment) = self { attachment.image != nil } else { false } }
}

extension Mention.Kind {
    /// The symbols the mention list draws for the same rows.
    var symbol: String {
        switch self {
        case .file: "doc.text"
        case .app: "app.fill"
        case .skill: "book"
        case .person: "person.crop.circle"
        case .photo: "photo"
        case .window: "macwindow"
        }
    }
}

extension Array where Element == ComposerSegment {
    /// All typed text, chips left out.
    var text: String { reduce(into: "") { if case .text(let text) = $1 { $0 += text } } }

    var hasChips: Bool { contains(where: \.isChip) }

    /// True when sending would say nothing: no chips and only whitespace.
    var isBlank: Bool { allSatisfy { if case .text(let text) = $0 { text.allSatisfy(\.isWhitespace) } else { false } } }

    var hasContent: Bool { contains { if case .text(let text) = $0 { !text.isEmpty } else { true } } }

    /// Text runs never touch and are never empty. O(n) in the text length.
    var normalized: [ComposerSegment] {
        var merged: [ComposerSegment] = []
        for segment in self {
            guard case .text(let text) = segment else { merged.append(segment); continue }
            if text.isEmpty { continue }
            if case .text(let before)? = merged.last { merged[merged.count - 1] = .text(before + text) } else { merged.append(segment) }
        }
        return merged
    }

    mutating func appendText(_ text: String) {
        guard !text.isEmpty else { return }
        if case .text(var run)? = last { removeLast(); run += text; append(.text(run)) } else { append(.text(text)) }
    }

    /// Makes `text` equal `new` and leaves every chip where it is. Only the edited stretch changes: the characters common to the start and end of both are kept, so an edit in
    /// an earlier run stays in that run. A pure insertion goes after any chips at that spot. O(text length).
    mutating func setText(_ new: String) {
        guard hasChips else { self = new.isEmpty ? [] : [.text(new)]; return }
        let (old, new) = (Array<Character>(text), Array<Character>(new))
        let head = zip(old, new).prefix { $0 == $1 }.count
        let tail = Swift.min(zip(old.reversed(), new.reversed()).prefix { $0 == $1 }.count, Swift.min(old.count, new.count) - head)
        remove(textRange: head..<(old.count - tail))
        insert([.text(String(new[head..<(new.count - tail)]))], atTextOffset: head)
    }

    /// Puts `segments` at `offset` characters into the text, after any chips already at that spot, splitting a run when the offset falls inside one.
    mutating func insert(_ segments: [ComposerSegment], atTextOffset offset: Int) {
        var seen = 0
        var slot = count
        for (index, segment) in enumerated() {
            guard case .text(let run) = segment else { continue }
            let length = run.count
            guard seen + length > offset else { seen += length; continue }
            let cut = Swift.max(offset - seen, 0)
            if cut > 0 {
                let split = run.index(run.startIndex, offsetBy: cut)
                self[index] = .text(String(run[..<split]))
                insert(.text(String(run[split...])), at: index + 1)
            }
            slot = cut > 0 ? index + 1 : index
            break
        }
        insert(contentsOf: segments, at: slot)
        self = normalized
    }

    private mutating func remove(textRange range: Range<Int>) {
        guard !range.isEmpty else { return }
        var seen = 0
        self = map { segment in
            guard case .text(let run) = segment else { return segment }
            defer { seen += run.count }
            let (from, to) = (Swift.max(range.lowerBound - seen, 0), Swift.min(range.upperBound - seen, run.count))
            guard from < to else { return segment }
            var characters = Array<Character>(run)
            characters.removeSubrange(from..<to)
            return .text(String(characters))
        }.normalized
    }
}

extension MentionItem.Group {
    /// The chip a picked row leaves in the draft.
    var mentionKind: Mention.Kind {
        switch self {
        case .files, .attachments: .file
        case .skills: .skill
        case .apps: .app
        case .people: .person
        case .photos: .photo
        case .windows: .window
        }
    }
}
