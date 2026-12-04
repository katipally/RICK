import RDesign
import SwiftUI
import UIKit

/// The voice conversation: Rick's mark in an orb that swells with the voice (the person's while listening, Rick's while speaking), what was said and Rick's reply as text, and the controls.
/// Closing it ends the conversation; leaving the app does not, since the session keeps going in the background and the Live Activity carries its buttons.
struct VoiceScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var session: VoiceSession?

    var body: some View {
        Group {
            if let session { content(session) } else { Color.clear }
        }
        .background(Color.rickSolid)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color.rickSolid)
        .task {
            guard session == nil else { return }
            let made = VoiceSession.current(app: app)
            session = made
            made.start()
        }
        .onDisappear { session?.end() }
    }

    private func content(_ session: VoiceSession) -> some View {
        let layout = verticalSize == .compact ? AnyLayout(HStackLayout(spacing: RickSpacing.xl)) : AnyLayout(VStackLayout(spacing: RickSpacing.lg))
        return layout {
            VStack(spacing: RickSpacing.md) {
                VoiceOrb(session: session)
                Text(status(of: session))
                    .font(.rickStatus)
                    .foregroundStyle(Color.rickTextPrimary)
                    .multilineTextAlignment(.center)
                    .contentTransition(.opacity)
                    .animation(RickMotion.content, value: session.phase)
            }
            .frame(maxHeight: .infinity)
            VStack(spacing: RickSpacing.lg) {
                words(session)
                controls(session)
            }
            .readableColumn()
        }
        .padding(RickSpacing.lg)
        .sensoryFeedback(RickHaptic.snap, trigger: session.listenCues)
        .sensoryFeedback(RickHaptic.push, trigger: session.sendCues)
        .onChange(of: session.phase) { _, phase in announce(phase) }
    }

    // MARK: words

    private func words(_ session: VoiceSession) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RickSpacing.md) {
                if !session.transcript.isEmpty {
                    Text(verbatim: session.transcript)
                        .font(.rickBody)
                        .foregroundStyle(Color.rickTextSecondary)
                        .accessibilityLabel(Text("You said: \(session.transcript)"))
                }
                if !session.reply.isEmpty {
                    Text(verbatim: session.reply)
                        .font(.rickLead)
                        .foregroundStyle(Color.rickTextPrimary)
                        .accessibilityLabel(Text("Rick: \(session.reply)"))
                }
                if let problem = session.problem {
                    Label { Text(verbatim: problem) } icon: { Image(systemName: RickTone.error.symbol) }
                        .font(.rickFootnote)
                        .foregroundStyle(Color.rickError)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.bottom)
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: .infinity)
    }

    // MARK: controls

    @ViewBuilder
    private func controls(_ session: VoiceSession) -> some View {
        if case .stopped(let message, let needsSettings) = session.phase {
            VStack(spacing: RickSpacing.md) {
                Text(verbatim: message).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).multilineTextAlignment(.center)
                if needsSettings {
                    Button { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } } label: {
                        Text("Open Settings").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                    }
                    .buttonStyle(.rick(.primary))
                } else {
                    Button { session.retry() } label: { Text("Try again").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                        .buttonStyle(.rick(.primary))
                }
                bar(session)
            }
        } else if session.phase == .paused {
            VStack(spacing: RickSpacing.md) {
                Button { session.retry() } label: { Text("Resume").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                    .buttonStyle(.rick(.primary))
                bar(session)
            }
        } else {
            bar(session)
        }
    }

    /// Side by side while they fit, one under another at accessibility sizes.
    private func bar(_ session: VoiceSession) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: RickSpacing.sm)) : AnyLayout(HStackLayout(spacing: RickSpacing.sm))
        return layout {
            Button { session.toggleMute() } label: {
                Label { session.isMuted ? Text("Unmute") : Text("Mute") } icon: { Image(systemName: session.isMuted ? "mic.slash.fill" : "mic.fill") }
                    .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .disabled(!session.isLive)
            Button { finish() } label: {
                Label("End", systemImage: "phone.down.fill").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.destructive))
            Button {
                session.end()
                app.closeSheetToType()
            } label: {
                Label("Type", systemImage: "keyboard").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .accessibilityHint(Text("Closes voice and returns to the keyboard"))
        }
    }

    private func finish() {
        session?.end()
        dismiss()
    }

    // MARK: status

    private func status(of session: VoiceSession) -> LocalizedStringKey {
        switch session.phase {
        case .preparing(let fraction):
            guard let fraction else { return "Getting ready" }
            return "Getting ready \(Int(fraction * 100)) percent"
        case .listening: return session.isMuted ? "Muted" : "Listening"
        case .thinking: return "Thinking"
        case .speaking: return "Speaking"
        case .paused: return "Paused"
        case .stopped(_, let needsSettings): return needsSettings ? "Microphone is off" : "Voice stopped"
        }
    }

    private func announce(_ phase: VoiceSession.Phase) {
        switch phase {
        case .listening: AccessibilityNotification.Announcement(String(localized: "Listening")).post()
        case .speaking: AccessibilityNotification.Announcement(String(localized: "Speaking")).post()
        case .paused: AccessibilityNotification.Announcement(String(localized: "Paused")).post()
        default: break
        }
    }
}

/// The loudness the halo follows: each frame moves it part of the way to the meter's reading, by the time since the last frame, so the halo glides at the display's rate whatever rate the meter reports at.
private final class LevelSmoother {
    private var level: Float = 0
    private var last: Date?
    private static let settling = 0.06
    /// The halo is at rest and the voice is silent, so there is nothing to draw until the meter moves.
    private(set) var resting = true

    func step(toward target: Float, at now: Date) -> Float {
        if let last, now > last { level += (target - level) * Float(1 - exp(-now.timeIntervalSince(last) / Self.settling)) }
        last = now
        resting = level < 0.002 && target < 0.002
        return level
    }
}

/// Rick's mark in a halo that swells with how loud the voice is. Its own view, so the level changing every frame redraws only this.
/// Under Reduce Motion the halo holds still and the state shows in the mark and its label.
private struct VoiceOrb: View {
    let session: VoiceSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var smoother = LevelSmoother()
    @State private var resting = true

    private static let frameInterval = 1.0 / 60
    private static let restingInterval = 0.1

    /// Tells the view, once per change, that the halo has settled or woken, so the timeline's pace follows.
    private func noteResting(_ now: Bool) {
        guard now != resting else { return }
        Task { @MainActor in resting = now }
    }

    private var markState: RickMarkState {
        switch session.phase {
        case .thinking, .speaking: .working
        case .stopped: .error
        default: .idle
        }
    }

    var body: some View {
        let moving = !reduceMotion && scenePhase == .active && session.isLive
        // 60 Hz while the halo moves, which is smoother than the eye needs even on a 120 Hz display, and a slow look at the meter while it is silent.
        TimelineView(.animation(minimumInterval: resting ? Self.restingInterval : Self.frameInterval, paused: !moving)) { context in
            let level = moving ? CGFloat(smoother.step(toward: session.level, at: context.date)) : 0
            let _ = noteResting(moving && smoother.resting)
            ZStack {
                Circle().fill(Color.rickAccent.opacity(RickOpacity.wash)).scaleEffect(1 + 0.5 * level)
                Circle().fill(Color.rickAccent.opacity(RickOpacity.tint)).scaleEffect(0.78 + 0.3 * level)
                RickMarkView(state: markState, size: RickSize.voiceMark * 2)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: RickSize.sheetMax / 2, maxHeight: RickSize.sheetMax / 2)
        .accessibilityHidden(true)
    }
}
