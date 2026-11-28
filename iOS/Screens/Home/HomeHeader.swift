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

/// The chats button, Rick's status capsule and the Rick panel button, in the one glass group the header holds.
/// The capsule says the most urgent thing: what waits on the person, what Rick or the Mac is doing, or how the Mac is.
struct HomeHeader: View {
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The mark's check or cross, held for a beat after a turn ends before it settles back to idle.
    @State private var beat: RickMarkState?

    private var compact: Bool { sizeClass != .regular }

    var body: some View {
        let thread = app.thread
        let line = app.headerStatus
        // No merge distance: the capsule's avatar and pill rest a few points apart and must stay two shapes.
        RickGlassGroup(spacing: 0) {
            HStack(alignment: .top, spacing: RickSpacing.sm) {
                chatsButton
                Spacer(minLength: 0)
                Button { app.sheet = .yourMac } label: {
                    StatusCapsule(title: "Rick", status: line?.text, state: beat ?? thread.markState, tone: line?.tone)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Your Mac")
                .accessibilityIdentifier("statusCapsule")
                Spacer(minLength: 0)
                panelButton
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

    private var chatsButton: some View {
        Button {
            if compact { app.showChats(compact: true) } else { app.showsSidebar.toggle() }
        } label: { RickGlassIcon(systemName: "sidebar.left", label: "Open chats") }
            .buttonStyle(.plain)
            .contextMenu {
                Button("New side chat", systemImage: "square.and.pencil") {
                    app.choose { Task { if let id = await app.chats.newSideChat() { await app.thread.show(segment: id) } } }
                }
                Button("Search chats", systemImage: "magnifyingglass") { app.choose { app.searchChats(compact: compact) } }
            }
    }

    private var panelButton: some View {
        Button { app.showPanel(compact: compact) } label: { RickGlassMarkIcon(label: "Rick menu", badge: needsYou ? Color.rickWarning : nil) }
            .buttonStyle(.plain)
            .accessibilityValue(needsYou ? Text("Needs you") : Text(""))
            .contextMenu {
                Button("View screen", systemImage: "display") { app.choose { app.watch(.display) } }
                    .disabled(app.viewer.unreachable != nil)
                Button("Your Mac", systemImage: "macbook") { app.choose { app.present(.yourMac) } }
                Button("Routines", systemImage: "checklist") { app.choose { app.showPanel(compact: compact, page: .routines) } }
            }
    }
}

extension ThreadModel {
    var markState: RickMarkState {
        switch status {
        case .idle: .idle
        case .thinking, .step, .macWorking: .working
        case .needsYou: .needsYou
        case .failed: .error
        }
    }

    var statusLine: String? {
        switch status {
        case .thinking: String(localized: "Thinking")
        case .failed where notReady != nil: String(localized: "Needs setup")
        case .step(let words), .needsYou(let words), .macWorking(let words), .failed(let words): words
        case .idle: nil
        }
    }

    var statusTone: RickTone? {
        switch status {
        case .needsYou: .warning
        case .idle, .thinking, .step, .macWorking, .failed: nil
        }
    }
}
