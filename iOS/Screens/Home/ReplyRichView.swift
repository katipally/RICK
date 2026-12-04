import MarkdownUI
import RCore
import RDesign
import SwiftUI
import UIKit

/// Rick's reply in order: Markdown text, cards the model drew, images. Rendered as it streams, so a token re-parses only the block it lands in.
struct ReplyRichView: View {
    let reply: Reply
    /// The reply is still being written, so its newest text fades in word by word.
    var streaming = false
    /// Sends a card's press as a message and says whether it went.
    let press: (String) -> Bool
    /// Answers again from the message this reply answered. Offered under the error of a failed reply.
    var retry: (() -> Void)?

    @Environment(AppModel.self) private var app

    var body: some View {
        let newestText = reply.parts.lastIndex { if case .text = $0 { true } else { false } }
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            if !reply.thinking.isEmpty { ThinkingDisclosure(text: reply.thinking, live: streaming) }
            // Parts only ever append, so position is a stable identity.
            ForEach(Array(reply.parts.enumerated()), id: \.offset) { index, part in
                switch part {
                case .text(let text):
                    let live = streaming && index == newestText
                    ReplyMarkdown(text: text, streaming: live).streamFade(streaming: live, text: text)
                case .widget(let card): WidgetView(card: card, send: press)
                case .image(let source):
                    if let file = source.file {
                        ThumbnailView(file: file, fill: false)
                            .clipShape(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous))
                            .accessibilityLabel(Text("Image"))
                            .accessibilityAddTraits(.isImage)
                    } else {
                        Label("Image", systemImage: "photo").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                    }
                case .tool: EmptyView()
                }
            }
            if let problem {
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(problem).font(.rickFootnote).foregroundStyle(Color.rickError)
                    if let retry, case .failed = reply.end, app.settings.canRunTurn {
                        Button("Retry", action: retry)
                            .font(.rickCaptionMedium)
                            .foregroundStyle(Color.rickAccent)
                            .buttonStyle(.plain)
                            .frame(minHeight: RickSize.hitTarget)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    private var problem: String? {
        switch reply.end {
        case .failed(let words), .unavailable(let words): words
        default: nil
        }
    }
}

/// Rick's reasoning, apart from the answer: open while it is being written and folded once the reply is done. A tap opens or folds it at any time.
private struct ThinkingDisclosure: View {
    let text: String
    let live: Bool
    @State private var open: Bool

    init(text: String, live: Bool) {
        self.text = text
        self.live = live
        _open = State(initialValue: live)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            Text(verbatim: text)
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Thinking", systemImage: "brain")
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextSecondary)
        }
        .onChange(of: live) { _, now in open = now }
        .rickAnimation(.morph, value: open)
    }
}

/// Splits at blank lines outside code fences into blocks that each keep their own view, so a finished block is never parsed again.
/// While the reply streams, its last block is parsed again with every token, so one that has grown past `liveLimit` (a long list or code fence) is drawn as plain text until it closes.
private struct ReplyMarkdown: View {
    let text: String
    let streaming: Bool
    @ScaledMetric(relativeTo: .body) private var bodySize = ReplyMarkdown.designBodySize
    private static let designBodySize = UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
    private static let liveLimit = 600

    var body: some View {
        let blocks = Self.blocks(of: text)
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            ForEach(blocks.indices, id: \.self) { index in
                let live = streaming && index == blocks.count - 1
                Block(source: blocks[index], bodySize: bodySize, live: live, plain: live && blocks[index].utf8.count > Self.liveLimit)
            }
        }
    }

    /// O(n) in the text, with one pass over its lines.
    static func blocks(of text: String) -> [String] {
        var blocks: [String] = []
        var current = ""
        var fenced = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("```") { fenced.toggle() }
            if line.isEmpty, !fenced {
                if !current.isEmpty { blocks.append(current); current = "" }
                continue
            }
            if !current.isEmpty { current += "\n" }
            current += line
        }
        if !current.isEmpty { blocks.append(current) }
        return blocks
    }

    /// Holds only comparable values, so SwiftUI skips a block whose source did not change.
    private struct Block: View {
        let source: String
        let bodySize: CGFloat
        /// The block still growing: parsed each time and never cached, since each token makes a new source.
        let live: Bool
        let plain: Bool

        /// Parsed blocks by source, so a cell made again (a scroll back, a reload) does not parse a finished block again. Bounded by count and by bytes of source.
        private static let parsed: NSCache<NSString, Parsed> = {
            let cache = NSCache<NSString, Parsed>()
            cache.countLimit = 400
            cache.totalCostLimit = 1_000_000
            return cache
        }()

        private final class Parsed {
            let content: MarkdownContent
            init(_ content: MarkdownContent) { self.content = content }
        }

        private var content: MarkdownContent {
            guard !live else { return MarkdownContent(source) }
            let key = source as NSString
            if let hit = Self.parsed.object(forKey: key) { return hit.content }
            let content = MarkdownContent(source)
            Self.parsed.setObject(Parsed(content), forKey: key, cost: source.utf8.count)
            return content
        }

        var body: some View {
            if plain {
                Text(verbatim: source)
                    .font(.system(size: bodySize, design: source.hasPrefix("```") ? .monospaced : .default))
                    .foregroundStyle(Color.rickTextPrimary)
                    .lineSpacing(bodySize * 0.2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Markdown(content).markdownTheme(.reply(bodySize: bodySize)).markdownSoftBreakMode(.lineBreak)
            }
        }
    }
}
