import RDesign
import RPhone
import RSync
import SwiftUI

/// Rick's presence in the header: a glass avatar holding the mark, and under it a separate glass pill with Rick's name and the one line that matters now.
/// The pill hugs its text and truncates it to the room the header gives, so it never reaches the buttons beside it.
/// It speaks as one element, "Rick, working, exporting attachments", and takes its tap and hint from the button that wraps it.
/// The header's `RickGlassGroup` must keep a spacing under the gap between the two shapes, or they melt back into one.
struct StatusCapsule: View {
    let title: String
    /// The live line, or nil when there is nothing to say.
    let status: String?
    let state: RickMarkState
    /// Colors a dot before the status. The status text carries the meaning, so the dot is hidden from VoiceOver.
    var tone: RickTone?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .footnote) private var dot = RickSize.dot

    var body: some View {
        VStack(spacing: RickSpacing.xxs) {
            Avatar(state: state)
            VStack(spacing: 0) {
                HStack(spacing: RickSpacing.xxs) {
                    Text(title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                    Image(systemName: "chevron.forward")
                        .font(.rickGlyph)
                        .foregroundStyle(Color.rickTextSecondary)
                        .accessibilityHidden(true)
                }
                ZStack {
                    if let status {
                        HStack(spacing: RickSpacing.xs) {
                            if let tone {
                                Circle().fill(tone.color).frame(width: dot, height: dot).accessibilityHidden(true)
                            }
                            Text(status)
                                .font(.rickFootnote)
                                .foregroundStyle(Color.rickTextSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .id(status)
                        .transition(RickMotion.swap(reduceMotion: reduceMotion))
                    }
                }
            }
            .padding(.horizontal, RickSpacing.md)
            .padding(.vertical, RickSpacing.xs)
            .rickBarGlass(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
        }
        .rickAnimation(RickMotion.panel, value: status)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
    }

    private var spokenLabel: String {
        [title, status ?? stateName].compactMap { $0 }.joined(separator: ", ")
    }

    private var stateName: String? {
        switch state {
        case .idle: nil
        case .working: String(localized: "working")
        case .needsYou: String(localized: "needs your OK")
        case .complete: String(localized: "done")
        case .error: String(localized: "problem")
        }
    }

    /// Sized here so the header's cap on text size reaches the metric it scales.
    private struct Avatar: View {
        let state: RickMarkState
        @ScaledMetric(relativeTo: .body) private var side = StatusCapsuleSize.avatar

        var body: some View {
            RickMarkView(state: state, size: StatusCapsuleSize.mark)
                .frame(width: side, height: side)
                .rickBarGlass(Circle())
        }
    }
}

/// One line for the header's pill. `tone` tints the dot before it.
struct HeaderStatus: Equatable {
    let text: String
    var tone: RickTone?
}

extension AppModel {
    /// The most urgent thing to say, in order: something waits on the person, Rick is working or has failed, the Mac is working, the phone is offline, then how the Mac is.
    /// Nil when there is nothing to say, such as before any Mac has been seen.
    var headerStatus: HeaderStatus? {
        let status = thread.status
        if case .needsYou(let words) = status { return HeaderStatus(text: words, tone: .warning) }
        if work.snapshot.approvals.contains(where: { $0.state == .pending }) { return HeaderStatus(text: String(localized: "Waiting for you"), tone: .warning) }
        switch status {
        case .failed where thread.notReady != nil: return HeaderStatus(text: String(localized: "Needs setup"), tone: .warning)
        case .failed(let words): return HeaderStatus(text: words, tone: .error)
        case .thinking: return HeaderStatus(text: String(localized: "Thinking"))
        case .step(let words): return HeaderStatus(text: words)
        case .macWorking(let words): return HeaderStatus(text: String(localized: "Mac working: \(words)"))
        case .idle, .needsYou: break
        }
        if sync.status == .offline { return HeaderStatus(text: String(localized: "Offline")) }
        guard let mac = work.mac else { return nil }
        switch mac.state {
        case .online, .onBattery:
            return HeaderStatus(text: mac.activeTaskTitle.map { String(localized: "Mac working: \($0)") } ?? String(localized: "Mac online"), tone: .success)
        case .lowPower: return HeaderStatus(text: String(localized: "Mac in low power mode"), tone: .warning)
        case .asleep: return HeaderStatus(text: String(localized: "Mac asleep"))
        case .notRunning: return HeaderStatus(text: String(localized: "Rick closed on Mac"))
        case .unknown: return nil
        }
    }
}
