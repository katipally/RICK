import RChat
import SwiftUI

/// What a message or status means, so the same meaning always gets the same color and glyph.
enum SettingsTone {
    case neutral, success, warning, error

    var color: Color {
        switch self {
        case .neutral: .rickTextSecondary
        case .success: .rickSuccess
        case .warning: .rickWarning
        case .error: .rickError
        }
    }

    var symbol: String {
        switch self {
        case .neutral: "info.circle"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "exclamationmark.circle.fill"
        }
    }
}

// MARK: Text

extension View {
    /// The small supporting line under a setting.
    func settingsFootnote(_ color: Color = .rickTextTertiary) -> some View {
        font(.rickFootnote).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    /// A text field in the house look, for use where `.roundedBorder` would bring the system's.
    func rickField() -> some View {
        textFieldStyle(.plain).padding(RickSpacing.sm)
            .background(RoundedRectangle(cornerRadius: RickRadius.control).fill(Color.rickSurface)
                .overlay(RoundedRectangle(cornerRadius: RickRadius.control).strokeBorder(Color.rickStroke)))
    }
}

/// A glyph and a sentence in a tone's color.
struct StatusLabel: View {
    let text: LocalizedStringKey
    var tone = SettingsTone.neutral
    var symbol: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xxs) {
            Image(systemName: symbol ?? tone.symbol).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }.font(.rickCaption).foregroundStyle(tone.color)
    }
}

// MARK: Layout

/// One scrolling page of a Settings tab or a History section.
struct SettingsPage<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RickSpacing.lg) { content }
                .font(.rickBody).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, RickSpacing.xs)
        }
        .scrollBounceBehavior(.basedOnSize)
        .toggleStyle(RickToggleStyle())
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
        HStack(spacing: RickSpacing.md) {
            SettingsLabel(title: title, footnote: footnote, footnoteColor: .rickTextTertiary).frame(maxWidth: .infinity, alignment: .leading)
            trailing.layoutPriority(1)
        }
    }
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
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            Button { open.toggle() } label: {
                HStack(spacing: RickSpacing.xs) {
                    Image(systemName: "chevron.right").font(.rickGlyph).rotationEffect(.degrees(open ? 90 : 0))
                    Text(title).font(.rickRow)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Color.rickTextSecondary).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? Text("Expanded") : Text("Collapsed"))
            if open { content().transition(.opacity) }
        }
        .rickAnimation(.reveal, value: open)
    }
}

// MARK: Controls

/// A pill track with one pill under the chosen option.
struct RickSegmented<Value: Hashable>: View {
    /// What the group chooses, read by VoiceOver before the options.
    let label: LocalizedStringKey
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    @Namespace private var pill

    var body: some View {
        HStack(spacing: RickSize.tabGap) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button { selection = option } label: {
                    Text(title(option)).font(.rickRow).lineLimit(1)
                        .foregroundStyle(selected ? Color.rickTextPrimary : Color.rickTextSecondary)
                        .padding(.vertical, RickSpacing.xs).padding(.horizontal, RickSpacing.sm)
                        .frame(maxWidth: .infinity)
                        .background { if selected { Capsule().fill(Color.rickSurfaceActive).matchedGeometryEffect(id: "pill", in: pill) } }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(RickSize.tabGap)
        .background(Capsule().fill(Color.rickSurface).overlay(Capsule().strokeBorder(Color.rickStroke)))
        .rickAnimation(.morph, value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// A menu that shows the chosen option. A stored value the list does not offer, such as one typed into settings.json, stays on the list.
struct SettingsMenu<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String

    var body: some View {
        let shown = options.contains(selection) ? options : options + [selection]
        Menu {
            Picker("", selection: $selection) { ForEach(shown, id: \.self) { Text(title($0)).tag($0) } }
                .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: RickSpacing.xs) {
                Text(title(selection)).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary)
            }
            .font(.rickCaption).foregroundStyle(Color.rickTextPrimary)
            .padding(.vertical, RickSpacing.xs).padding(.horizontal, RickSpacing.sm)
            .background(Capsule().fill(Color.rickSurface).overlay(Capsule().strokeBorder(Color.rickStroke)))
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(format(value))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(value + step, range.upperBound)
            case .decrement: value = max(value - step, range.lowerBound)
            @unknown default: break
            }
        }
    }

    private func button(_ symbol: String, label: LocalizedStringKey, delta: Int) -> some View {
        let target = min(max(value + delta, range.lowerBound), range.upperBound)
        return Button { value = target } label: {
            Image(systemName: symbol).font(.rickGlyph).foregroundStyle(Color.rickTextPrimary)
                .padding(RickSpacing.xs).background(Circle().fill(Color.rickSurfaceActive)).contentShape(Circle())
        }
        .buttonStyle(.rick(.ghost, size: .bare)).disabled(target == value).accessibilityLabel(label)
    }
}

// MARK: Errors and notes

/// The one place a Settings or History section reports a failed change, or says what an action did.
/// A later change clears it, and so does Dismiss.
@MainActor @Observable
final class SettingsReport {
    struct Message: Equatable {
        let text: String
        let tone: SettingsTone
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
