import RChat
import SwiftUI

// MARK: Text

extension View {
    /// The small supporting line under a setting.
    func settingsFootnote(_ color: Color = .rickTextTertiary) -> some View {
        font(.rickFootnote).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    /// A text field in the house look, for use where `.roundedBorder` would bring the system's. `focused` is for a field SwiftUI cannot see the focus of.
    func rickField(focused: Bool = false) -> some View { modifier(RickFieldChrome(forced: focused)) }
}

private struct RickFieldChrome: ViewModifier {
    let forced: Bool
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous)
        content.textFieldStyle(.plain).focused($focused).padding(RickSpacing.sm)
            .background(shape.fill(Color.rickSurface)
                .overlay(shape.strokeBorder(Color.rickStroke))
                .overlay { if focused || forced { shape.strokeBorder(Color.rickAccent, lineWidth: 2) } })
    }
}

/// A glyph and a sentence in a tone's color.
struct StatusLabel: View {
    let text: LocalizedStringKey
    var tone = RickTone.neutral
    var symbol: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xxs) {
            Image(systemName: symbol ?? tone.symbol).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }.font(.rickCaption).foregroundStyle(tone.color)
    }
}

// MARK: Layout

/// One scrolling page of a Settings tab or a History section. Its sections are built as they scroll into view, so a tab opens on what is on screen.
struct SettingsPage<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: RickSpacing.lg) { content }
                .font(.rickBody).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, RickSpacing.xs)
        }
        .scrollBounceBehavior(.basedOnSize)
        .rickScrollEdges()
        .writingToolsAffordanceVisibility(.hidden)
        .toggleStyle(RickToggleStyle())
        .disclosureGroupStyle(RickDisclosureStyle())
    }
}

/// An optional uppercase title over a card that holds a group of rows.
struct SettingsSection<Content: View>: View {
    let title: LocalizedStringKey?
    var actionTitle: LocalizedStringKey?
    var action: (() -> Void)?
    let content: Content

    init(_ title: LocalizedStringKey? = nil, actionTitle: LocalizedStringKey? = nil, action: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.actionTitle = actionTitle; self.action = action; self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            if let title { RickSectionHeader(title: title, actionTitle: actionTitle, action: action) }
            VStack(alignment: .leading, spacing: RickSpacing.md) { content }
                .frame(maxWidth: .infinity, alignment: .leading).rickCard()
        }
    }
}

private struct SettingsLabel: View {
    let title: LocalizedStringKey
    let footnote: LocalizedStringKey?
    let footnoteColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            Text(title).font(.rickBody).foregroundStyle(Color.rickTextPrimary).fixedSize(horizontal: false, vertical: true)
            if let footnote { Text(footnote).settingsFootnote(footnoteColor) }
        }
    }
}

/// A label with an optional footnote and a control at its trailing end.
struct SettingsRow<Trailing: View>: View {
    let title: LocalizedStringKey
    var footnote: LocalizedStringKey?
    let trailing: Trailing

    init(_ title: LocalizedStringKey, footnote: LocalizedStringKey? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title; self.footnote = footnote; self.trailing = trailing()
    }

    var body: some View {
        LabeledContent { trailing } label: { SettingsLabel(title: title, footnote: footnote, footnoteColor: .rickTextTertiary) }
            .labeledContentStyle(SettingsRowStyle())
            .environment(\.settingsRowTitle, title)
    }
}

/// The row's own layout in place of the system's, which would tint the trailing content secondary.
private struct SettingsRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: RickSpacing.md) {
            configuration.label.frame(maxWidth: .infinity, alignment: .leading)
            configuration.content.layoutPriority(1)
        }
    }
}

extension EnvironmentValues {
    /// The enclosing row's title, for a control that has no label of its own.
    @Entry var settingsRowTitle: LocalizedStringKey?
}

/// A row whose trailing control is the house switch.
struct SettingsToggle: View {
    let title: LocalizedStringKey
    var footnote: LocalizedStringKey?
    var footnoteColor = Color.rickTextTertiary
    @Binding var isOn: Bool

    init(_ title: LocalizedStringKey, footnote: LocalizedStringKey? = nil, footnoteColor: Color = .rickTextTertiary, isOn: Binding<Bool>) {
        self.title = title; self.footnote = footnote; self.footnoteColor = footnoteColor; _isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) { SettingsLabel(title: title, footnote: footnote, footnoteColor: footnoteColor) }
    }
}

/// A collapsed-by-default group. Its content is not built until it opens.
struct SettingsDisclosure<Content: View>: View {
    let title: LocalizedStringKey
    let content: () -> Content
    @State private var open = false

    init(_ title: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.content = content
    }

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: RickSpacing.lg) { content() }.padding(.top, RickSpacing.sm)
        } label: {
            Text(title).font(.rickRow).foregroundStyle(Color.rickTextSecondary)
        }
        .disclosureGroupStyle(RickDisclosureStyle())
    }
}

/// The one disclosure: the label and a trailing chevron as one button, and the content only while open.
struct RickDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.layoutDirection) private var direction

    func makeBody(configuration: Configuration) -> some View {
        func expand(_ on: Bool) -> KeyPress.Result {
            guard configuration.isExpanded != on else { return .ignored }
            configuration.isExpanded = on
            return .handled
        }
        return VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Button { configuration.isExpanded.toggle() } label: {
                HStack(spacing: RickSpacing.xs) {
                    configuration.label
                    RickChevron(open: configuration.isExpanded)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.rick(.ghost, size: .bare))
            .onKeyPress(.rightArrow) { expand(direction == .leftToRight) }
            .onKeyPress(.leftArrow) { expand(direction == .rightToLeft) }
            .accessibilityValue(configuration.isExpanded ? Text("Expanded") : Text("Collapsed"))
            if configuration.isExpanded { configuration.content.transition(.opacity) }
        }
        .rickAnimation(.reveal, value: configuration.isExpanded)
    }
}

// MARK: Controls

/// A track of equal options with one glass pill under the chosen one.
struct RickSegmented<Value: Hashable>: View {
    /// What the group chooses, read by VoiceOver before the options.
    let label: LocalizedStringKey
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    /// Unseen things behind an option, shown as a count on its cell.
    var badge: (Value) -> Int = { _ in 0 }

    var body: some View {
        RickTabs(options.map { RickTabItem($0, title($0), badge: badge($0)) }, selection: $selection, style: .segment)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
    }
}

/// A menu that shows the chosen option. A stored value the list does not offer, such as one typed into settings.json, stays on the list.
struct SettingsMenu<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    @Environment(\.settingsRowTitle) private var rowTitle

    var body: some View {
        let shown = options.contains(selection) ? options : options + [selection]
        Menu {
            Picker("", selection: $selection) { ForEach(shown, id: \.self) { Text(title($0)).tag($0) } }
                .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: RickSpacing.xs) {
                Text(title(selection)).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary).accessibilityHidden(true)
            }
            .font(.rickCaption).foregroundStyle(Color.rickTextPrimary)
            .padding(.vertical, RickSpacing.xs).padding(.horizontal, RickSpacing.sm)
            .background(Capsule().fill(Color.rickSurface).overlay(Capsule().strokeBorder(Color.rickStroke)))
            .rickHitTarget()
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize(horizontal: false, vertical: true)
        .help(title(selection))
        .accessibilityLabel(rowTitle ?? "Setting")
        .accessibilityValue(title(selection))
    }
}

/// The value and a minus and a plus button, clamped to `range`.
struct RickStepper: View {
    /// The setting's name, which VoiceOver says with the value.
    let label: LocalizedStringKey
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1
    var format: (Int) -> String = { "\($0)" }

    var body: some View {
        HStack(spacing: RickSpacing.sm) {
            Text(format(value)).font(.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
            button("minus", label: "Decrease", delta: -step)
            button("plus", label: "Increase", delta: step)
        }
        .contentShape(.focusEffect, Capsule())
        .focusable()
        .onKeyPress(.upArrow) { value = target(step); return .handled }
        .onKeyPress(.downArrow) { value = target(-step); return .handled }
        .accessibilityRepresentation { Stepper(value: $value, in: range, step: step) { Text(label) }.accessibilityValue(format(value)) }
    }

    private func target(_ delta: Int) -> Int { min(max(value + delta, range.lowerBound), range.upperBound) }

    private func button(_ symbol: String, label: LocalizedStringKey, delta: Int) -> some View {
        let next = target(delta)
        return Button { value = next } label: {
            Image(systemName: symbol).font(.rickGlyph).foregroundStyle(Color.rickTextPrimary)
                .padding(RickSpacing.xs).background(Circle().fill(Color.rickSurfaceActive)).contentShape(Circle())
        }
        .buttonStyle(.rick(.ghost, size: .bare)).disabled(next == value).accessibilityLabel(label)
    }
}

// MARK: Errors and notes

/// The one place a Settings or History section reports a failed change, or says what an action did.
/// A later change clears it, and so does Dismiss.
@MainActor @Observable
final class SettingsReport {
    struct Message: Equatable {
        let text: String
        let tone: RickTone
    }
    nonisolated static let inert = SettingsReport()
    private(set) var message: Message?

    nonisolated init() {}

    func attempt(_ operation: () throws -> Void) {
        message = nil
        do { try operation() } catch { fail(error) }
    }

    func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        message = nil
        Task { do { try await operation() } catch { fail(error) } }
    }

    func fail(_ text: String) { message = Message(text: text, tone: .error) }
    func fail(_ error: any Error) { fail((error as? ChatError)?.userMessage ?? error.localizedDescription) }
    func dismiss() { message = nil }
}

extension EnvironmentValues {
    @Entry var settingsReport = SettingsReport.inert
}

/// Shows the report's message, or else a standing problem such as an unreadable settings file, which has nothing to dismiss.
struct SettingsBanner: View {
    let report: SettingsReport
    var standing: String?

    var body: some View {
        Group {
            if let message = report.message {
                HStack(alignment: .top, spacing: RickSpacing.sm) {
                    StatusLabel(text: "\(message.text)", tone: message.tone)
                    Spacer(minLength: 0)
                    Button("Dismiss") { report.dismiss() }.font(.rickCaption)
                }
            } else if let standing {
                StatusLabel(text: "\(standing)", tone: .error)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickAnimation(.reveal, value: report.message)
    }
}
