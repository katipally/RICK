import RCore
import SwiftUI

/// One task: the person's message in a bubble, then Rick's reply with no bubble at all.
struct TurnView: View {
    let turn: Turn
    let model: PhoneModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !turn.goal.isEmpty {
                Text(turn.goal)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.tint.opacity(0.16), in: .rect(cornerRadius: 20, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.leading, 40)
            }
            ForEach(Array(turn.reply.parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .text(let text): ReplyText(text: text)
                case .tool(let step): ToolRow(step: step)
                case .widget(let card): WidgetCardView(card: card) { action, values in Task { await model.press(card, action: action, values: values) } }
                }
            }
            if turn.reply.end != nil, !turn.reply.parts.isEmpty, let ranOn = turn.reply.ranOn { Text(ranOn).font(.footnote).foregroundStyle(.secondary) }
            if let end = turn.reply.end { EndNote(end: end) } else if turn.isLive { Working(turn: turn, model: model) }
            else if turn.reply.parts.isEmpty { Text(turn.status.phrase).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}

extension TaskStatus {
    var phrase: String {
        switch self {
        case .queued: "Waiting to start"
        case .running: "Working"
        case .waiting: "Waiting"
        case .needsApproval: "Needs your approval"
        case .needsInput: "Needs your input"
        case .paused: "Paused"
        case .completed: "Done"
        case .failed: "Did not finish"
        case .cancelled: "Stopped"
        }
    }
}

/// Markdown with the line breaks kept. A reply past `limit` characters shows its start until asked for the rest, so a huge reply cannot stall scrolling.
private struct ReplyText: View {
    static let limit = 6_000
    let text: String
    @State private var all = false

    var body: some View {
        let shown = all || text.count <= Self.limit ? text : String(text.prefix(Self.limit))
        VStack(alignment: .leading, spacing: 6) {
            Text((try? AttributedString(markdown: shown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(shown))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if shown.count < text.count {
                Button("Show all \(text.count.formatted()) characters") { all = true }.font(.footnote)
            }
        }
    }
}

private struct ToolRow: View {
    let step: ToolStep

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.name.replacingOccurrences(of: "_", with: " ").capitalized).font(.subheadline.weight(.medium))
                if !step.argument.isEmpty { Text(step.argument).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer(minLength: 8)
            if let duration = step.duration { Text(duration.formatted(.number.precision(.fractionLength(1))) + " s").font(.caption).foregroundStyle(.secondary).monospacedDigit() }
        }
        .padding(10)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(step.name), \(step.status.rawValue)")
    }

    private var symbol: String {
        switch step.status { case .running: "ellipsis.circle"; case .done: "checkmark.circle.fill"; case .failed: "exclamationmark.circle.fill"; case .denied: "hand.raised.fill" }
    }

    private var color: Color {
        switch step.status { case .running: .secondary; case .done: .green; case .failed: .red; case .denied: .orange }
    }
}

private struct Working: View {
    let turn: Turn
    let model: PhoneModel
    @State private var steering = false
    @State private var words = ""

    var body: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(turn.status.phrase).font(.footnote).foregroundStyle(.secondary)
            Spacer()
            if turn.status.isWorking { Button("Steer") { steering = true }.font(.footnote).buttonStyle(.bordered) }
            Button("Stop") { Task { await model.stop(turn.id) } }.font(.footnote).buttonStyle(.bordered)
        }
        .alert("Tell Rick", isPresented: $steering) {
            TextField("Added after the current step", text: $words)
            Button("Send") { let text = words; words = ""; Task { await model.steer(turn.id, text) } }
            Button("Cancel", role: .cancel) { words = "" }
        }
    }
}

private struct EndNote: View {
    let end: ReplyEnd

    var body: some View {
        switch end {
        case .complete: EmptyView()
        case .stopped: note("Stopped", "stop.circle")
        case .interrupted: note("Interrupted. Rick restarted before this finished.", "exclamationmark.arrow.circlepath")
        case .cutOff: note("Rick ran out of room and stopped mid-answer.", "scissors")
        case .failed(let why), .unavailable(let why): note(why, "exclamationmark.triangle")
        }
    }

    private func note(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.footnote).foregroundStyle(.secondary)
    }
}
