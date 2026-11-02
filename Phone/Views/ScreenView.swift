import RLink
import SwiftUI
import UIKit

/// The Mac's screen, live, to watch only. It is on only while this is open, says so in red, and the Stop button and closing both turn it off on the Mac.
/// The Mac also stops it by itself after a time limit or when Screen Recording is turned off, and this says which; only a tap on Watch again starts it again.
struct ScreenView: View {
    let model: PhoneModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch model.screen {
                case .on:
                    if let data = model.screenFrame, let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                            .accessibilityLabel("Your Mac's screen")
                    } else { ProgressView("Waiting for the first picture") }
                case .needsPermission:
                    ContentUnavailableView("Rick cannot see your screen", systemImage: "lock.display", description: Text("Screen Recording is off for Rick, so the picture stopped. Turn it on in System Settings, Privacy and Security, on your Mac."))
                case .unavailable:
                    ContentUnavailableView("Your screen is not available", systemImage: "display.trianglebadge.exclamationmark", description: Text("Your Mac may be offline, or it has no display to share, or the picture stopped."))
                case .timedOut:
                    ContentUnavailableView {
                        Label("Stopped watching", systemImage: "clock.badge.xmark")
                    } description: {
                        Text("Your Mac stops sharing its screen after a while, so it never stays on by accident.")
                    } actions: {
                        Button("Watch again") { Task { await model.watchScreen(true) } }.buttonStyle(.borderedProminent)
                    }
                case .off: ProgressView()
                }
            }
            .safeAreaInset(edge: .bottom) {
                if model.screen == .on {
                    VStack(spacing: 4) {
                        Button("Take over", systemImage: "hand.tap") {}.buttonStyle(.bordered).disabled(true)
                        Text("Taking over your Mac from here is not available yet. You can watch, not touch.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.padding(.horizontal).padding(.vertical, 8).frame(maxWidth: .infinity).background(.bar)
                }
            }
            .navigationTitle("Screen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { if model.screen == .on { Label("Live", systemImage: "circle.fill").font(.caption.bold()).foregroundStyle(.red) } }
                ToolbarItem(placement: .confirmationAction) { Button("Stop") { dismiss() } }
            }
        }
        .task { await model.watchScreen(true) }
        .onDisappear { Task { await model.watchScreen(false) } }
    }
}
