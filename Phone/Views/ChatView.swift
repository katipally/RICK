import RCore
import SwiftUI

struct ChatView: View {
    let model: PhoneModel
    @State private var showTasks = false
    @State private var showMac = false
    @State private var scrollTo: TaskID?
    @State private var height: CGFloat = 800
    @ScaledMetric private var column = 680

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(model.feed.turns) { turn in
                            TurnView(turn: turn, model: model).id(turn.id)
                        }
                        ForEach(model.outbox.messages) { WaitingRow(message: $0, model: model) }
                    }
                    .frame(maxWidth: column, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal)
                    .padding(.vertical, 12)
                }
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                .overlay { if model.feed.turns.isEmpty, model.outbox.messages.isEmpty { EmptyChat(link: model.link) } }
                .onChange(of: scrollTo) { _, id in if let id { withAnimation { proxy.scrollTo(id, anchor: .top) }; scrollTo = nil } }
            }
            .safeAreaInset(edge: .top, spacing: 0) { StatusBanner(model: model) }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 8) {
                    ApprovalStack(model: model, cap: height * 0.45)
                    ComposerView(model: model)
                }
                .frame(maxWidth: column)
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .padding(.bottom, 8)
                .background(.bar)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .navigationTitle(model.mac?.name ?? "Rick")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { Button { showMac = true } label: { MacChip(model: model) }.buttonStyle(.plain) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showTasks = true } label: { Label("Tasks", systemImage: "checklist") }
                        .badge(model.feed.turns.filter(\.isLive).count)
                }
            }
            .sheet(isPresented: $showTasks) { TasksView(model: model) { scrollTo = $0 } }
            .sheet(isPresented: $showMac) { MacView(model: model) }
            .overlay(alignment: .top) { Toast(text: Bindable(model).notice) }
            #if DEBUG
            .onAppear {
                let open = ProcessInfo.processInfo.environment["RICK_OPEN"]
                showTasks = open == "tasks"; showMac = open == "mac" || open == "screen"
            }
            #endif
        }
    }
}

/// A message written while the Mac was out of reach: it stays here, marked as waiting, and goes out once when the link is back.
private struct WaitingRow: View {
    let message: Outbox.Message
    let model: PhoneModel

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(message.goal)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(.tint.opacity(0.08), in: .rect(cornerRadius: 20, style: .continuous))
                .padding(.leading, 40)
            HStack(spacing: 8) {
                Label("Waiting for your Mac", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
                Button("Cancel", role: .destructive) { model.cancelWaiting(message.id) }.font(.caption).buttonStyle(.borderless)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .combine)
    }
}

/// Cards take the room they need, up to `cap`; past that they scroll, so the composer and the chat stay reachable at large text sizes.
private struct ApprovalStack: View {
    let model: PhoneModel
    let cap: CGFloat
    @State private var natural: CGFloat = 0

    var body: some View {
        if !model.feed.pendingApprovals.isEmpty {
            ScrollView {
                VStack(spacing: 8) { ForEach(model.feed.pendingApprovals) { card in ApprovalCardView(card: card, model: model) } }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { natural = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(natural, cap))
        }
    }
}

private struct EmptyChat: View {
    let link: PhoneModel.Link
    var body: some View {
        switch link {
        case .online: ContentUnavailableView("Ask Rick anything", systemImage: "sparkles", description: Text("Rick runs on your Mac. Tasks you start here show up here."))
        case .offline(let why): ContentUnavailableView("Your Mac is offline", systemImage: "moon.zzz", description: Text(why))
        case .revoked: ContentUnavailableView("This phone was removed", systemImage: "xmark.shield", description: Text("Your Mac no longer lists this phone. Forget it and pair again."))
        default: ProgressView()
        }
    }
}

/// Offline and revoked states, kept in view above the chat so a task that looks stuck says why.
private struct StatusBanner: View {
    let model: PhoneModel

    var body: some View {
        switch model.link {
        case .offline(let why):
            banner(why, symbol: "moon.zzz", action: ("Retry", { model.stop(); model.start() }))
        case .revoked:
            banner("Your Mac removed this phone.", symbol: "xmark.shield", action: ("Pair again", { model.forget() }))
        case .connecting:
            banner("Connecting to your Mac", symbol: "arrow.triangle.2.circlepath", action: nil)
        default: EmptyView()
        }
    }

    private func banner(_ text: String, symbol: String, action: (String, () -> Void)?) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { Label(text, systemImage: symbol).font(.footnote); Spacer(); if let action { Button(action.0, action: action.1).buttonStyle(.bordered) } }
            VStack(alignment: .leading) { Label(text, systemImage: symbol).font(.footnote); if let action { Button(action.0, action: action.1).buttonStyle(.bordered) } }
        }
        .padding(.horizontal).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }
}

struct MacChip: View {
    let model: PhoneModel

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 0) {
                Text(model.mac?.name ?? "Rick").font(.headline).lineLimit(1)
                Text(model.link.label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch model.link { case .online: .green; case .connecting: .orange; default: .gray }
    }
}

extension PhoneModel.Link {
    var label: String {
        switch self {
        case .unpaired: "Not paired"
        case .connecting: "Connecting"
        case .online(.nearby): "Same Wi-Fi"
        case .online(.direct): "Direct"
        case .online(.tailscale): "Tailscale"
        case .online(.offline): "Offline"
        case .offline: "Offline"
        case .revoked: "Removed"
        }
    }
}

/// A one-line message that clears itself.
private struct Toast: View {
    @Binding var text: String?

    var body: some View {
        if let text {
            Text(text)
                .font(.subheadline)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(.regularMaterial, in: .capsule)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: text) { try? await Task.sleep(for: .seconds(4)); self.text = nil }
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}
