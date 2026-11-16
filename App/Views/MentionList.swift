import AppKit
import SwiftUI

/// The `@` list under the composer, which the `/` command list reuses: Files, Skills, Attachments, Apps, People, Photos and Windows with the matched letters bold. It scrolls inside `maxHeight`
/// and follows the highlighted row.
struct MentionList: View {
    let rows: [MentionRow]
    let highlighted: String?
    let maxHeight: CGFloat
    let onHover: (String) -> Void
    let onPick: (MentionRow) -> Void

    @State private var contentHeight: CGFloat = 0
    /// Where the pointer was at the last hover change; a row that scrolls under a parked pointer is not a choice.
    @State private var pointer = NSEvent.mouseLocation

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if rows.isEmpty {
                        Text("No matches")
                            .font(.rickCaption)
                            .foregroundStyle(Color.rickTextTertiary)
                            .frame(maxWidth: .infinity)
                            .padding(RickSpacing.sm)
                    }
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index == 0 || rows[index - 1].item.group != row.item.group {
                            Text(row.item.group.title.localizedUppercase)
                                .font(.rickFootnote.weight(.semibold))
                                .tracking(0.5)
                                .foregroundStyle(Color.rickTextTertiary)
                                .padding(.horizontal, RickSpacing.sm)
                                .padding(.top, index == 0 ? RickSpacing.xxs : RickSpacing.sm)
                        }
                        Button { onPick(row) } label: {
                            MentionRowView(row: row, highlighted: row.id == highlighted)
                        }
                        .buttonStyle(.plain)
                        .onHover { inside in
                            guard inside, NSEvent.mouseLocation != pointer else { return }
                            pointer = NSEvent.mouseLocation
                            onHover(row.id)
                        }
                        .id(row.id)
                    }
                }
                .padding(RickSpacing.xs)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .rickScrollEdges()
            .frame(height: min(contentHeight, maxHeight))
            .rickGlass(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
            .onChange(of: highlighted) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }
}

private struct MentionRowView: View {
    let row: MentionRow
    let highlighted: Bool
    @State private var fileIcon: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: RickSpacing.sm) {
                icon.frame(width: RickSize.rowIcon, height: RickSize.rowIcon)
                title
                    .lineLimit(row.item.access == .ready ? 1 : 2)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                Spacer(minLength: RickSpacing.sm)
                if let detail {
                    Text(detail)
                        .lineLimit(1)
                        .truncationMode(row.item.group == .files ? .head : .tail)
                        .foregroundStyle(Color.rickTextTertiary)
                }
            }
            .font(.rickRow)
            .foregroundStyle(Color.rickTextPrimary)
            if let snippet = row.item.snippet, !snippet.isEmpty {
                Text(snippet)
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickTextTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, RickSize.rowIcon + RickSpacing.sm)
            }
        }
        .padding(.horizontal, RickSpacing.sm)
        .padding(.vertical, RickSpacing.xs)
        .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(highlighted ? Color.rickSurfaceActive : .clear))
        .rickAnimation(RickMotion.micro, value: highlighted)
        .contentShape(Rectangle())
        .task(id: row.item.detail) {
            guard [.files, .apps].contains(row.item.group) else { return }
            let path = row.item.detail
            fileIcon = await Task.detached { NSWorkspace.shared.icon(forFile: path) }.value
        }
    }

    /// What tells two rows with one name apart: what a skill does, or the folder a file is in.
    private var detail: String? {
        switch row.item.group {
        case .skills, .commands: row.item.detail
        case .files: (URL(fileURLWithPath: row.item.detail).deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        case .apps: nil
        case .attachments, .people, .photos, .windows: row.item.detail.isEmpty ? nil : row.item.detail
        }
    }

    @ViewBuilder private var icon: some View {
        if let symbol {
            Image(systemName: symbol).font(.rickGlyph)
        } else if let fileIcon {
            Image(nsImage: fileIcon).resizable()
        }
    }

    /// Rows with no file behind them draw a symbol; a row asking for access shows a lock.
    private var symbol: String? {
        if row.item.access != .ready { return "lock" }
        switch row.item.group {
        case .skills: return "book"
        case .attachments: return "paperclip"
        case .people: return "person.crop.circle"
        case .photos: return "photo"
        case .windows: return "macwindow"
        case .commands: return "command"
        case .files, .apps: return nil
        }
    }

    private var title: Text {
        let name = row.item.title
        guard !row.match.isEmpty else { return Text(name) }
        let before = Text(name[..<row.match.lowerBound]).foregroundStyle(Color.rickTextSecondary)
        let hit = Text(name[row.match]).fontWeight(.bold)
        let after = Text(name[row.match.upperBound...]).foregroundStyle(Color.rickTextSecondary)
        return Text("\(before)\(hit)\(after)")
    }
}
