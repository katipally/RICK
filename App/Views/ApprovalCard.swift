import RChat
import SwiftUI

/// An approval request shown inline in the transcript, under the tool step that waits on it.
struct ApprovalCard: View {
    let request: ApprovalRequest
    /// Requests waiting, this one included. Shown as "1 of N" since the queue is first in, first out.
    let total: Int
    let isArmed: Bool
    /// Tallest the exact detail may grow before it scrolls, so the buttons stay on screen.
    let detailHeight: CGFloat
    let onDecide: (ApprovalDecision) -> Void

    @State private var detailContentHeight: CGFloat = 0

    private var isHigh: Bool { request.risk == .high }
    private var tint: Color { isHigh ? .rickWarning : .rickAccent }
    private var toolName: String { request.tool == "mcp" ? "MCP" : request.tool.capitalized }
    private var symbol: String {
        switch request.tool {
        case "shell": "terminal"
        case "mail": "envelope"
        case "messages": "message"
        case "files": "folder"
        case "calendar": "calendar"
        case "reminders": "checklist"
        case "clipboard": "doc.on.clipboard"
        case "contacts": "person.crop.circle"
        case "apps": "macwindow"
        case "shortcuts": "square.stack.3d.up"
        case "web": "globe"
        case "notify": "bell"
        case "mcp": "puzzlepiece.extension"
        case "computer", "desktop": "cursorarrow.click.2"
        default: "hand.raised"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(toolName).font(.rickRow)
                Text(request.action).font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
                Spacer(minLength: 8)
                if isHigh {
                    Label("High risk", systemImage: "exclamationmark.triangle.fill")
                        .font(.rickFootnote.weight(.semibold))
                        .foregroundStyle(Color.rickWarning)
                }
                if total > 1 {
                    Text("1 of \(total)").font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary)
                }
            }
            .lineLimit(1)
            if !request.headline.isEmpty {
                Text(request.headline).font(.rickBody).foregroundStyle(Color.rickTextPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !request.detail.isEmpty { detail }
            buttons
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous).hitSurface())
        .background(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
            .fill(isHigh ? Color.rickWarning.opacity(0.10) : Color.rickSurface))
        .overlay(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
            .strokeBorder(isHigh ? Color.rickWarning.opacity(0.4) : Color.rickStroke, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(isHigh ? "High risk approval" : "Approval") needed. \(toolName) \(request.action).\(total > 1 ? " 1 of \(total)." : "")")
        .accessibilityAction(named: "Deny") { onDecide(.deny) }
        .accessibilityAction(named: "Allow once") { if isArmed { onDecide(.allowOnce) } }
        .accessibilityAction(named: "Always allow") { if isArmed, request.canRemember { onDecide(.alwaysAllow) } }
        .onAppear { AccessibilityNotification.Announcement("Approval needed: \(request.headline)").post() }
    }

    private var detail: some View {
        ScrollView {
            Text(request.detail)
                .font(isHigh ? .system(size: 11, design: .monospaced) : .rickCaption)
                .foregroundStyle(Color.rickTextSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailContentHeight = $0 }
        }
        .frame(height: min(detailContentHeight, detailHeight))
        .scrollBounceBehavior(.basedOnSize)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(.black.opacity(0.3)))
        .accessibilityLabel("Exact details")
        .accessibilityValue(request.detail)
    }

    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { deny; Spacer(minLength: 0); allowButtons }
            VStack(alignment: .trailing, spacing: 6) { allowButtons; deny }
        }
        .controlSize(.small)
    }

    private var deny: some View {
        Button("Deny") { onDecide(.deny) }
            .keyboardShortcut(.cancelAction)
            .accessibilityHint("Declines this action. Shortcut: Escape")
    }

    private var allowButtons: some View {
        HStack(spacing: 8) {
            if request.canRemember {
                Button("Always allow") { onDecide(.alwaysAllow) }
                    .accessibilityHint("Allows now and skips asking for this action in future")
            }
            Button("Allow once") { onDecide(.allowOnce) }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .tint(tint)
                .accessibilityHint("Allows this action once. Shortcut: Command Return")
        }
        .disabled(!isArmed)
        .opacity(isArmed ? 1 : 0.5)
    }
}
