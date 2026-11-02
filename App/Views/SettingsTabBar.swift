import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, models, voice, permissions, connections, memory, extensions, agentTasks, about

    var id: String { rawValue }
    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    var label: String {
        switch self {
        case .general: "General"
        case .models: "Models"
        case .voice: "Voice"
        case .permissions: "Permissions"
        case .connections: "Connections"
        case .memory: "Memory"
        case .extensions: "Extensions"
        case .agentTasks: "Agent tasks"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .models: "cpu"
        case .voice: "mic"
        case .permissions: "lock.shield"
        case .connections: "square.grid.2x2"
        case .memory: "brain"
        case .extensions: "puzzlepiece.extension"
        case .agentTasks: "checklist"
        case .about: "info.circle"
        }
    }

    /// The tab `step` places away, stopping at either end.
    func moved(by step: Int) -> SettingsTab {
        Self.allCases[min(max(index + step, 0), Self.allCases.count - 1)]
    }
}

/// Icons in a glass track. Only the selected tab shows its label, and a glass pill slides to it, its leading edge
/// reaching the new tab before the trailing edge follows. Label widths are measured, never assumed.
struct SettingsTabBar: View {
    let selection: SettingsTab
    var flagged: Set<SettingsTab> = []
    let onSelect: (SettingsTab) -> Void
    @State private var labelWidths: [SettingsTab: CGFloat] = [:]
    @State private var lower: CGFloat = 0
    @State private var upper: CGFloat = 0
    @State private var movingUp = true
    @FocusState private var focused: Bool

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
        .opacity(labelWidths.count == SettingsTab.allCases.count ? 1 : 0)
        .focusable().focused($focused).focusEffectDisabled()
        .onKeyPress(.leftArrow) { onSelect(selection.moved(by: -1)); return .handled }
        .onKeyPress(.rightArrow) { onSelect(selection.moved(by: 1)); return .handled }
        .onChange(of: selection) { old, new in
            movingUp = new.index > old.index
            place(new)
        }
        .onChange(of: labelWidths) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { place(selection) }
        }
    }

    private func cell(_ tab: SettingsTab) -> some View {
        let selected = tab == selection
        return Button {
            focused = true
            onSelect(tab)
        } label: {
            HStack(spacing: RickSpacing.xxs) {
                Image(systemName: tab.symbol).font(.rickTabGlyph)
                    .frame(width: RickSize.tab, height: RickSize.tab)
                    .overlay(alignment: .topTrailing) {
                        if flagged.contains(tab) { Circle().fill(Color.rickWarning).frame(width: RickSize.dot, height: RickSize.dot).padding(RickSpacing.sm) }
                    }
                Text(tab.label).font(.rickRow).lineLimit(1).fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { labelWidths[tab] = $0 }
                    .opacity(selected ? 1 : 0)
                    .rickAnimation(selected ? .reveal : .dismiss, value: selected)
            }
            .foregroundStyle(selected ? Color.rickTextPrimary : Color.rickTextSecondary)
            .frame(width: width(of: tab, selected: selected), height: RickSize.tab, alignment: .leading)
            .clipped()
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(tab.label)
        .accessibilityLabel(flagged.contains(tab) ? "\(tab.label), needs attention" : tab.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func width(of tab: SettingsTab, selected: Bool) -> CGFloat {
        RickSize.tab + (selected ? RickSpacing.xxs + (labelWidths[tab] ?? 0) + RickSpacing.sm : 0)
    }

    /// Every tab before the selected one is collapsed, so its left edge is a fixed count of cells in.
    private func place(_ tab: SettingsTab) {
        lower = CGFloat(tab.index) * (RickSize.tab + RickSize.tabGap)
        upper = lower + width(of: tab, selected: true)
    }

    private func edge(leading: Bool) -> Animation {
        RickMotion.animation(.morph, reduceMotion: false).delay(leading ? 0 : RickMotion.edgeLag)
    }
}
