import RHome
import SwiftUI

extension Suggestion.Kind {
    var symbol: String {
        switch self {
        case .reminder: "bell.fill"
        case .promise: "text.bubble.fill"
        case .followUp: "arrowshape.turn.up.left.fill"
        case .memory: "brain.head.profile"
        case .sideChat: "bubble.left.and.bubble.right.fill"
        case .routine: "clock.arrow.circlepath"
        case .meeting: "person.2.fill"
        case .attention: "envelope.badge.fill"
        case .other: "sparkles"
        }
    }
}

/// The compact pill's label: the kind's icon, the title and how many more wait. Long titles truncate; the tap and the dismiss are the caller's.
struct SuggestionPillLabel: View {
    let item: Suggestion
    let more: Int

    var body: some View {
        Label {
            HStack(spacing: RickSpacing.xs) {
                Text(item.title).foregroundStyle(Color.rickTextPrimary).lineLimit(1).truncationMode(.tail)
                if more > 0 { Text("+\(more)").monospacedDigit().foregroundStyle(Color.rickTextSecondary).layoutPriority(1) }
            }
        } icon: {
            Image(systemName: item.kind.symbol).foregroundStyle(item.urgency == .urgent ? Color.rickWarning : Color.rickAccent)
        }
        .font(.rickStatus)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(more > 0 ? "Rick suggests: \(item.title). \(more) more waiting" : "Rick suggests: \(item.title)")
    }
}

/// A suggestion's card in the pill's slot: its text or sections of rows scroll inside the room the canvas leaves, and the buttons stay in view.
/// Generic on purpose: a brief is a `Suggestion` whose `card` holds sections of rows, each with its own actions.
struct SuggestionCardView: View {
    let center: ProactiveCenter
    /// The measuring copy shows everything unscrolled, so the pill knows the height it wants.
    var sizing = false

    @State private var bodyHeight: CGFloat = 0

    var body: some View {
        if let item = center.current {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                if sizing {
                    content(item)
                } else {
                    ScrollView {
                        content(item).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
                    }
                    .frame(maxHeight: bodyHeight)
                    .scrollBounceBehavior(.basedOnSize)
                }
                if !item.actions.isEmpty { buttons(item.actions, of: item) }
                dismissRow(item)
                if center.more > 0 { Text("\(center.more) more waiting").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
            }
            .padding(RickSpacing.md)
            .contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Suggestion: \(item.title)")
            .onAppear {
                guard !sizing else { return }
                AccessibilityNotification.Announcement(String(localized: "Suggestion: \(item.title)")).post()
            }
        }
    }

    private func content(_ item: Suggestion) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xs) {
                Image(systemName: item.kind.symbol).foregroundStyle(item.urgency == .urgent ? Color.rickWarning : Color.rickAccent).accessibilityHidden(true)
                Text(item.title).font(.rickRow).foregroundStyle(Color.rickTextPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let card = item.card {
                ForEach(card.sections) { section in
                    VStack(alignment: .leading, spacing: RickSpacing.xs) {
                        if let title = section.title { Text(title).font(.rickFootnote.weight(.semibold)).foregroundStyle(Color.rickTextSecondary).accessibilityAddTraits(.isHeader) }
                        ForEach(section.rows) { row in rowView(row, of: item) }
                    }
                }
            } else if let detail = item.detail, !detail.isEmpty {
                Text(detail).font(.rickBody).foregroundStyle(Color.rickTextPrimary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func rowView(_ row: SuggestionCard.Row, of item: Suggestion) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: RickSpacing.sm) { rowText(row); Spacer(minLength: RickSpacing.sm); buttons(row.actions, of: item, small: true) }
            VStack(alignment: .leading, spacing: RickSpacing.xs) { rowText(row); buttons(row.actions, of: item, small: true) }
        }
        .padding(RickSpacing.sm)
        .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickWell))
        .accessibilityElement(children: .contain)
    }

    private func rowText(_ row: SuggestionCard.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xs) {
            if let symbol = row.symbol { Image(systemName: symbol).foregroundStyle(Color.rickTextSecondary).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                Text(row.title).font(.rickBody).foregroundStyle(Color.rickTextPrimary)
                if let detail = row.detail, !detail.isEmpty { Text(detail).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func buttons(_ actions: [Suggestion.Action], of item: Suggestion, small: Bool = false) -> some View {
        if !actions.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { if !small { Spacer(minLength: 0) }; ForEach(actions) { button($0, of: item) } }
                VStack(alignment: .trailing, spacing: RickSpacing.xs) { ForEach(actions) { button($0, of: item) } }
            }
            .controlSize(.small)
            .fixedSize(horizontal: small, vertical: false)
        }
    }

    private func button(_ action: Suggestion.Action, of item: Suggestion) -> some View {
        Button(action.label) { Task { await center.perform(action.id, on: item.id) } }
            .buttonStyle(.rick(action.role == .primary ? .primary : action.role == .dismiss ? .ghost : .secondary))
    }

    private func dismissRow(_ item: Suggestion) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.sm) { hide; Spacer(minLength: 0); notNow(item); never(item) }
            VStack(alignment: .trailing, spacing: RickSpacing.xs) { notNow(item); never(item); hide }
        }
        .controlSize(.small)
    }

    private var hide: some View {
        Button { center.collapse() } label: { Label("Hide", systemImage: "chevron.up") }
            .buttonStyle(.rick(.ghost))
            .help("Close the card and keep the suggestion")
    }

    private func notNow(_ item: Suggestion) -> some View {
        Button("Not now") { center.notNow(id: item.id) }
            .buttonStyle(.rick())
            .help("Ask again later")
    }

    private func never(_ item: Suggestion) -> some View {
        Button("Never for this") { center.neverForThis(id: item.id) }
            .buttonStyle(.rick(.ghost))
            .help("Never suggest this again")
    }
}
