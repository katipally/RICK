import AppKit
import SwiftUI

/// The small floating bar that says a demo is being recorded, on top of every app, with a way to stop it.
@MainActor
final class DemoIndicatorPanel {
    private var panel: NSPanel?
    private static let edgeGap: CGFloat = 24

    func show(session: DemoSession) {
        let host = NSHostingView(rootView: DemoIndicatorView(session: session))
        let panel = panel ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.contentView = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.setContentSize(host.fittingSize)
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + Self.edgeGap))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct DemoIndicatorView: View {
    let session: DemoSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let activity = RickActivity.shared

    /// The bar grows with its text up to this width, then the note under it wraps.
    private static let widest: CGFloat = 420
    private static let pulsePeriod = 1.8

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            HStack(spacing: RickSpacing.sm) {
                TimelineView(.animation(minimumInterval: activity.frameInterval, paused: reduceMotion)) { context in
                    let phase = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.pulsePeriod) / Self.pulsePeriod
                    Image(systemName: "record.circle.fill").foregroundStyle(Color.rickError)
                        .opacity(1 - (1 - RickOpacity.disabled) * (0.5 - 0.5 * cos(2 * .pi * phase)))
                }
                .accessibilityHidden(true)
                Text("Recording a demo · \(session.stepCount) steps").font(.rickRow).monospacedDigit()
                Button("Stop") { Task { await session.finish() } }.buttonStyle(.rick(.primary, size: .compact)).accessibilityHint("Ends the recording and drafts a skill")
                Button("Cancel") { session.cancel() }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityHint("Throws the recording away")
            }
            if session.reachedLimit {
                Text("That is as many steps as one demo holds. Stop to review it.").settingsFootnote(.rickWarning)
            } else if session.typingBlind {
                Text("Typing is not recorded. Allow Rick in System Settings, Privacy, Input Monitoring to include it.").settingsFootnote(.rickWarning)
            }
        }
        .padding(RickSpacing.md)
        .frame(maxWidth: Self.widest, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous).strokeBorder(Color.rickStroke))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rick is recording a demo")
    }
}

/// Where the person reads, changes and saves the drafted skill.
@MainActor
final class DemoReviewWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private static let minimumContent = NSSize(width: 420, height: 360)

    func show(session: DemoSession) {
        let host = NSHostingController(rootView: DemoReviewView(session: session))
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.title = String(localized: "Review what Rick learned")
        window.styleMask = [.titled, .closable, .resizable]
        window.isReleasedWhenClosed = false
        window.contentMinSize = Self.minimumContent
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size ?? Self.minimumContent
        window.setContentSize(NSSize(width: min(max(screen.width * 0.4, Self.minimumContent.width), screen.width * 0.9), height: min(max(screen.height * 0.7, Self.minimumContent.height), screen.height * 0.9)))
        window.center()
        window.delegate = self
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        let closing = window
        window = nil
        closing?.delegate = nil
        closing?.close()
    }

    /// Closing the window with the red button is a cancel, so a draft is never left half-held.
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        window = nil
        DemoSession.shared.cancel()
    }
}

private struct DemoReviewView: View {
    @Bindable var session: DemoSession
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            Text("Rick wrote down your steps as a skill. Read it, change anything, then save. Passwords and codes were never recorded.").settingsFootnote()
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text("Name").font(.rickCaption.weight(.semibold))
                RickTextField("Name", text: $session.draft.name, autocorrects: false)
                Text("Lowercase words joined by hyphens.").settingsFootnote()
            }
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text("When to use it").font(.rickCaption.weight(.semibold))
                RickTextField("Description", text: $session.draft.description, lines: 1...4)
            }
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text("Steps").font(.rickCaption.weight(.semibold))
                TextEditor(text: $session.draft.instructions)
                    .font(.rickMono).writingToolsBehavior(.complete).scrollContentBackground(.hidden).padding(RickSpacing.sm)
                    .background(RoundedRectangle(cornerRadius: RickRadius.control).fill(Color.rickSurface).overlay(RoundedRectangle(cornerRadius: RickRadius.control).strokeBorder(Color.rickStroke)))
                    .frame(maxHeight: .infinity)
            }
            schedule
            if let error = session.error { StatusLabel(text: "\(error)", tone: .error) }
            HStack {
                Spacer(minLength: 0)
                Button("Discard") { session.cancel() }
                Button("Save skill") { saving = true; Task { await session.save(); saving = false } }
                    .buttonStyle(.rick(.primary)).disabled(saving || session.draft.name.isEmpty || session.draft.instructions.isEmpty)
            }
        }
        .padding(RickSpacing.lg)
        .toggleStyle(RickToggleStyle())
        .buttonStyle(.rick())
    }

    @ViewBuilder private var schedule: some View {
        Toggle("Also run it on a schedule", isOn: Binding(get: { session.schedule != nil }, set: { session.schedule = $0 ? DemoSession.Schedule() : nil }))
        if session.schedule != nil {
            HStack(spacing: RickSpacing.md) {
                DatePicker("Time", selection: Binding(get: { session.schedule?.time ?? .now }, set: { session.schedule?.time = $0 }), displayedComponents: .hourAndMinute).labelsHidden()
                Toggle("Weekdays only", isOn: Binding(get: { session.schedule?.weekdaysOnly ?? false }, set: { session.schedule?.weekdaysOnly = $0 }))
            }
            Toggle("Run it once now with me after saving, to see what it needs", isOn: Binding(get: { session.schedule?.runOnceNow ?? false }, set: { session.schedule?.runOnceNow = $0 }))
            Text("Scheduled runs work without you, so anything that needs an approval is declined. You can change or remove it in the Routines tab.").settingsFootnote()
        }
    }
}
