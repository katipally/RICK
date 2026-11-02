import AppIntents
import RLink
import SwiftUI

func icon(_ state: RunActivity) -> String { state.ask == nil ? "bolt.fill" : "hand.raised.fill" }
func headline(_ state: RunActivity) -> String { state.ask?.action ?? state.title }
func count(_ state: RunActivity) -> String { state.ask == nil ? "\(state.running)" : "Ask" }

struct LockScreenView: View {
    let state: RunActivity
    let stale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(state.ask == nil ? "Rick is working" : "Rick needs your OK", systemImage: icon(state))
                .font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
            Text(headline(state)).font(.headline).lineLimit(3)
            if stale {
                Text("Open Rick for the latest.").font(.caption).foregroundStyle(.secondary)
            } else if let ask = state.ask {
                AskButtons(ask: ask)
            } else if state.running > 1 {
                Text("\(state.running) tasks running").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Allow once and Deny only. Rick never offers "always allow" here, and a missed window means Deny.
struct AskButtons: View {
    let ask: RunActivity.Ask

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack { buttons }
                VStack { buttons }
            }
            HStack(spacing: 4) {
                Text("No answer means Deny in")
                Text(timerInterval: Date.now...max(.now, ask.expiresAt), countsDown: true).monospacedDigit()
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var buttons: some View {
        Button(intent: DenyIntent(approval: ask.id)) { Text("Deny").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
        Button(intent: AllowOnceIntent(approval: ask.id)) { Text("Allow once").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
    }
}
