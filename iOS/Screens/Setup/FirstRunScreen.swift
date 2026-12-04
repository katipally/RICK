import RDesign
import SwiftUI

/// First-run setup, shown over everything until it is finished: what Rick is, where it thinks, the Mac and voice.
/// The step is kept on this iPhone, so a quit part way resumes on it. Every step can be skipped, and none blocks chatting.
struct FirstRunScreen: View {
    /// Set by "Open Rick settings"; the shell pushes Settings once this cover has left, since a push made while it leaves is dropped.
    @Binding var opensSettings: Bool
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(SetupProgress.stepKey) private var step = SetupStep.welcome
    @State private var check = ModelCheck.untested
    @State private var turn = Turn()

    /// Which way the last move went. The leaving page keeps the transition it was last drawn with, so a move sets this first and the step follows once it is drawn (`onChange`).
    private struct Turn: Equatable {
        var to: SetupStep?
        var forward = true
        var serial = 0
    }

    /// Forward slides the old page out to the left; back slides it out to the right. Reduce Motion crossfades.
    private var slide: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(insertion: .move(edge: turn.forward ? .trailing : .leading).combined(with: .opacity),
                           removal: .move(edge: turn.forward ? .leading : .trailing).combined(with: .opacity))
    }

    /// At accessibility sizes the buttons are tall enough to hide the page, so they scroll with it instead of sitting under it.
    private var pinsFooter: Bool { !typeSize.isAccessibilitySize }
    private var position: Int { SetupStep.allCases.firstIndex(of: step) ?? 0 }

    /// A step that cannot be left by Continue until it has done its job; Skip for now is always there beside it.
    private var satisfied: Bool {
        switch step {
        case .brain: check == .passed
        case .welcome, .mac, .voice: true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            RickStepCapsules(count: SetupStep.allCases.count, current: position, label: "Step \(position + 1) of \(SetupStep.allCases.count): \(step.title)")
                .padding([.horizontal, .top], RickSpacing.lg)
                .readableColumn()
            ScrollView {
                VStack(alignment: .leading, spacing: RickSpacing.lg) {
                    heading
                    page
                    if !pinsFooter { footer }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(RickSpacing.lg)
                .readableColumn()
            }
            .id(step)
            .transition(slide)
            .scrollDismissesKeyboard(.interactively)
            .scrollBounceBehavior(.basedOnSize)
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .safeAreaBar(edge: .bottom, spacing: 0) {
                if pinsFooter { footer.padding(RickSpacing.lg).readableColumn() }
            }
        }
        .background(Color.rickSolid)
        .rickAnimation(.morph, value: step)
        .onChange(of: turn) { _, now in if let to = now.to { step = to } }
        .task { await app.settings.refresh() }
    }

    // MARK: page

    private var heading: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            if step == .welcome, !typeSize.isAccessibilitySize { RickMarkView(state: .idle, size: RickSize.pillMark * 2) }
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text(step.title).font(typeSize.isAccessibilitySize ? .rickTitle : .rickGreeting).foregroundStyle(Color.rickTextPrimary).accessibilityAddTraits(.isHeader)
                Text(step.summary).font(typeSize.isAccessibilitySize ? .rickCaption : .rickBody).foregroundStyle(Color.rickTextSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var page: some View {
        switch step {
        case .welcome: WelcomeStep()
        case .brain: BrainStep(check: $check)
        case .mac: MacStep()
        case .voice: VoiceStep { opensSettings = true; finish() }
        }
    }

    // MARK: footer

    /// One row while it fits; long translations or large text stack it, so no button is ever cut off.
    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.sm) {
                back(fill: false)
                Spacer(minLength: 0)
                skip(fill: false)
                forward(fill: false)
            }
            VStack(spacing: RickSpacing.sm) {
                forward(fill: true)
                skip(fill: true)
                back(fill: true)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func label(_ title: LocalizedStringKey, fill: Bool) -> some View {
        Text(title).frame(maxWidth: fill ? .infinity : nil, minHeight: RickSize.hitTarget)
    }

    @ViewBuilder private func back(fill: Bool) -> some View {
        if step != .welcome { Button { move(by: -1) } label: { label("Back", fill: fill) }.buttonStyle(.rick(.secondary)) }
    }

    @ViewBuilder private func skip(fill: Bool) -> some View {
        if !satisfied { Button { move(by: 1) } label: { label("Skip for now", fill: fill) }.buttonStyle(.rick(.ghost)).foregroundStyle(Color.rickLink) }
    }

    private func forward(fill: Bool) -> some View {
        Button { step == .voice ? finish() : move(by: 1) } label: { label(step == .voice ? "Done" : "Continue", fill: fill) }
            .buttonStyle(.rick(.primary))
            .disabled(!satisfied)
    }

    private func move(by delta: Int) {
        let next = position + delta
        if SetupStep.allCases.indices.contains(next) { turn = Turn(to: SetupStep.allCases[next], forward: delta > 0, serial: turn.serial + 1) }
    }

    private func finish() {
        SetupProgress.finish()
        app.sheet = nil
    }
}
