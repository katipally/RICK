import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, models, voice, privacy, extensions

    var id: String { rawValue }
    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    var label: String {
        switch self {
        case .general: String(localized: "General", comment: "Settings tab")
        case .models: String(localized: "Models", comment: "Settings tab")
        case .voice: String(localized: "Voice", comment: "Settings tab")
        case .privacy: String(localized: "Privacy", comment: "Settings tab")
        case .extensions: String(localized: "Extensions", comment: "Settings tab")
        }
    }

    var symbol: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .models: "cpu"
        case .voice: "mic"
        case .privacy: "lock.shield"
        case .extensions: "puzzlepiece.extension"
        }
    }

    /// The tab `step` places away, stopping at either end.
    func moved(by step: Int) -> SettingsTab {
        Self.allCases[min(max(index + step, 0), Self.allCases.count - 1)]
    }
}

/// Every tab with its label in a glass track. When the labels do not all fit, only the selected tab keeps its label.
/// A glass pill slides to the selected tab, its leading edge reaching the new tab before the trailing edge follows.
/// Label widths are measured, never assumed.
struct SettingsTabBar: View {
    let selection: SettingsTab
    let onSelect: (SettingsTab) -> Void
    @State private var labelWidths: [SettingsTab: CGFloat] = [:]
    @State private var available: CGFloat = 0
    @State private var lower: CGFloat = 0
    @State private var upper: CGFloat = 0
    @State private var movingUp = true
    @FocusState private var focused: Bool

    private var measured: Bool { labelWidths.count == SettingsTab.allCases.count }
    private var showsAllLabels: Bool {
        measured && SettingsTab.allCases.reduce(0) { $0 + labeledWidth(of: $1) + RickSize.tabGap } - RickSize.tabGap <= available
    }

    var body: some View {
        ZStack(alignment: .leading) {
            RickEdge(value: lower) { lo in
                RickEdge(value: upper) { hi in
                    Capsule().fill(.clear).glassEffect(.regular, in: .capsule)
                        .frame(width: max(hi - lo, 0), height: RickSize.tab).offset(x: lo)
                }.rickAnimation(edge(leading: movingUp), value: upper)
            }.rickAnimation(edge(leading: !movingUp), value: lower)
            HStack(spacing: RickSize.tabGap) { ForEach(SettingsTab.allCases) { cell($0) } }
                .rickAnimation(.morph, value: selection)
        }
        .padding(RickSize.tabGap)
        .background(Capsule().fill(Color.rickSurface).overlay(Capsule().strokeBorder(Color.rickStroke)))
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width - 2 * RickSize.tabGap } action: { available = $0 }
        .opacity(measured && available > 0 ? 1 : 0)
        .focusable().focused($focused).focusEffectDisabled()
        .onKeyPress(.leftArrow) { onSelect(selection.moved(by: -1)); return .handled }
        .onKeyPress(.rightArrow) { onSelect(selection.moved(by: 1)); return .handled }
        .onChange(of: selection) { old, new in
            movingUp = new.index > old.index
            place(new)
        }
        .onChange(of: labelWidths) { replace() }
        .onChange(of: showsAllLabels) { replace() }
    }

    private func cell(_ tab: SettingsTab) -> some View {
        let selected = tab == selection
        let labeled = selected || showsAllLabels
        return Button {
            focused = true
            onSelect(tab)
        } label: {
            HStack(spacing: RickSpacing.xxs) {
                Image(systemName: tab.symbol).font(.rickTabGlyph)
                    .frame(width: RickSize.tab, height: RickSize.tab)
                Text(tab.label).font(.rickRow).lineLimit(1).fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { labelWidths[tab] = $0 }
                    .opacity(labeled ? 1 : 0)
                    .rickAnimation(labeled ? .reveal : .dismiss, value: labeled)
            }
            .frame(width: width(of: tab, selected: selected), height: RickSize.tab, alignment: .leading)
            .clipped()
            .contentShape(Capsule())
        }
        .buttonStyle(RickTabStyle(selected: selected))
        .help(tab.label)
        .accessibilityLabel(tab.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func labeledWidth(of tab: SettingsTab) -> CGFloat {
        RickSize.tab + RickSpacing.xxs + (labelWidths[tab] ?? 0) + RickSpacing.sm
    }

    private func width(of tab: SettingsTab, selected: Bool) -> CGFloat {
        selected || showsAllLabels ? labeledWidth(of: tab) : RickSize.tab
    }

    private func replace() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { place(selection) }
    }

    /// The cells before the selected one set its left edge.
    private func place(_ tab: SettingsTab) {
        lower = SettingsTab.allCases.prefix(tab.index).reduce(0) { $0 + width(of: $1, selected: false) + RickSize.tabGap }
        upper = lower + width(of: tab, selected: true)
    }

    private func edge(leading: Bool) -> Animation {
        RickMotion.animation(.morph, reduceMotion: false).delay(leading ? 0 : RickMotion.edgeLag)
    }
}
