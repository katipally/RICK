import RDesign
import RPhone
import RSync
import SwiftUI

extension ThreadStatus {
    /// A turn is in flight: Rick is thinking, on a step, waiting on the person, or the Mac is at work.
    var isRunning: Bool {
        switch self {
        case .idle, .failed: false
        case .thinking, .step, .needsYou, .macWorking: true
        }
    }
}

/// The sidebar button, Rick's status capsule and the menu button, melted together in the one glass group the header holds.
struct HomeHeader: View {
    @Binding var showsMenu: Bool
    @Environment(AppModel.self) private var app
    /// The mark's check or cross, held for a beat after a turn ends before it settles back to idle.
    @State private var beat: RickMarkState?

    var body: some View {
        let thread = app.thread
        RickGlassGroup {
            HStack(spacing: RickSpacing.sm) {
                RickGlassIconButton(systemName: "sidebar.left", label: "Open sidebar") { app.showsSidebar.toggle() }
                Spacer(minLength: 0)
                Button { app.sheet = .yourMac } label: {
                    StatusCapsule(title: "Rick", status: statusLine, state: beat ?? markState, tone: statusTone)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens your Mac")
                .accessibilityIdentifier("statusCapsule")
                Spacer(minLength: 0)
                menuButton
            }
        }
        .padding(.horizontal, RickSpacing.lg)
        .padding(.bottom, RickSpacing.md)
        .onChange(of: thread.status) { old, new in
            if case .failed = new { beat = .error } else if old.isRunning, new == .idle { beat = .complete }
        }
        .task(id: beat) {
            guard beat != nil, (try? await Task.sleep(for: .seconds(RickMotion.Mark.morph * 2))) != nil else { return }
            beat = nil
        }
    }

    private var needsYou: Bool { !app.routines.groups.needsYou.isEmpty }

    private var menuButton: some View {
        Button { showsMenu.toggle() } label: { RickGlassIcon(systemName: "ellipsis", label: "Rick menu") }
            .buttonStyle(.plain)
            .overlay(alignment: .topTrailing) {
                if needsYou {
                    Circle()
                        .fill(Color.rickWarning)
                        .frame(width: RickSize.dot, height: RickSize.dot)
                        .overlay(Circle().stroke(Color.rickSolid, lineWidth: RickSize.rule))
                        .padding(RickSpacing.xxs)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityValue(needsYou ? Text("Needs you") : Text(""))
    }

    private var markState: RickMarkState {
        switch app.thread.status {
        case .idle: .idle
        case .thinking, .step, .macWorking: .working
        case .needsYou: .needsYou
        case .failed: .error
        }
    }

    private var statusLine: String? {
        switch app.thread.status {
        case .thinking: String(localized: "Thinking")
        case .failed where app.thread.notReady != nil: String(localized: "Needs setup")
        case .step(let words), .needsYou(let words), .macWorking(let words), .failed(let words): words
        case .idle: app.sync.status == .offline ? String(localized: "Offline") : macLine
        }
    }

    private var statusTone: RickTone? {
        switch app.thread.status {
        case .thinking, .step, .macWorking, .failed: nil
        case .needsYou: .warning
        case .idle:
            switch app.work.mac?.state {
            case .online: .success
            case .asleep: .warning
            default: nil
            }
        }
    }

    private var macLine: String? {
        guard let mac = app.work.mac else { return nil }
        return switch mac.state {
        case .online: String(localized: "\(mac.name) online")
        case .onBattery: String(localized: "\(mac.name) on battery")
        case .lowPower: String(localized: "\(mac.name) in low power mode")
        case .asleep: String(localized: "\(mac.name) asleep")
        case .notRunning: String(localized: "Rick is closed on \(mac.name)")
        case .unknown: nil
        }
    }
}

/// The dropdown under the header: Routines, Memory, New side chat. Glass, because it belongs to the navigation layer, and solid under Reduce Transparency.
struct HomeMenu: View {
    @Binding var isPresented: Bool
    @Environment(AppModel.self) private var app

    var body: some View {
        let needsYou = app.routines.groups.needsYou.count
        VStack(spacing: 0) {
            row(String(localized: "Routines"), detail: needsYou > 0 ? String(localized: "\(needsYou) needs you") : nil) { app.route.append(.routines) }
            divider
            row(String(localized: "Memory")) { app.route.append(.memory) }
            divider
            row(String(localized: "New side chat")) {
                Task { if let id = await app.chats.newSideChat() { await app.thread.show(segment: id) } }
            }
        }
        .frame(maxWidth: RickSize.sheetMin)
        .rickBarGlass(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { isPresented = false }
    }

    private var divider: some View {
        Rectangle().fill(Color.rickStroke).frame(height: RickSize.hairline)
    }

    private func row(_ title: String, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button {
            isPresented = false
            action()
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.rickBody).foregroundStyle(Color.rickTextPrimary)
                if let detail { Text(detail).font(.rickFootnote).foregroundStyle(Color.rickWarning) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, RickSpacing.lg)
            .padding(.vertical, RickSpacing.sm)
            .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuRowStyle())
    }

    private struct MenuRowStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.background(configuration.isPressed ? Color.rickSurfaceActive : Color.clear)
        }
    }
}
