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
    /// Answers again from the message this reply answered. Offered next to the error of a failed reply.
    var retry: (() -> Void)?

    var body: some View {
        let newestText = reply.parts.lastIndex { if case .text = $0 { true } else { false } }
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            if !reply.thinking.isEmpty { ThinkingDisclosure(text: reply.thinking, live: streaming) }
            // Parts only ever append, so position is a stable identity.
            ForEach(Array(reply.parts.enumerated()), id: \.offset) { index, part in
                switch part {
                case .text(let text): ReplyMarkdown(text: text).streamFade(streaming: streaming && index == newestText, text: text)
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
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Text(problem).font(.rickFootnote).foregroundStyle(Color.rickError)
                    if let retry, case .failed = reply.end {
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
private struct ReplyMarkdown: View {
    let text: String
    @ScaledMetric(relativeTo: .body) private var bodySize = ReplyMarkdown.designBodySize
    private static let designBodySize = UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize

    var body: some View {
        let blocks = Self.blocks(of: text)
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            ForEach(blocks.indices, id: \.self) { Block(source: blocks[$0], bodySize: bodySize) }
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

        var body: some View { Markdown(source).markdownTheme(.reply(bodySize: bodySize)) }
    }
}
