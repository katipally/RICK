import CoreSpotlight
import RPhone
import RStore
import RSync
import SwiftChat
import SwiftUI

@main
struct RickIOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var app: AppModel
    @State private var attachments: AttachmentStore?
    @State private var blobs: (any AttachmentFetching)?
    @State private var shareIngest = ShareIngest()

    init() {
        LaunchSignpost.begin()
        ChatLayoutConstants.readableWidth = ChatTheme.readableWidth
        _app = State(initialValue: AppModel.shared)
    }

    var body: some Scene {
        WindowGroup {
            AdaptiveShell()
                .environment(app)
                .environment(\.attachmentStore, attachments)
                .environment(\.attachmentFetcher, blobs)
                .rickAppearance()
                .task {
                    delegate.app = app
                    await app.bootstrap()
                    await app.settings.refresh()
                    showSetupIfNeeded()
                    shareIngest.follow(app)
                    TaskActivityCenter.follow(app)
                    await shareIngest.run(into: app)
                }
                .onOpenURL(perform: open)
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    if let link = DeepLink(activity: activity) { delegate.route(link.url) }
                }
                .task {
                    guard let graph = try? await AppEnvironment.shared.resolve() else { return }
                    attachments = graph.attachments
                    blobs = graph.blobs
                }
                .onChange(of: scenePhase) { _, phase in
                    app.scenePhaseChanged(phase)
                    if phase == .active { Task { await shareIngest.run(into: app) } }
                    let shown = app.thread.shownFiles
                    Task { await AppEnvironment.shared.scenePhaseChanged(phase, keeping: shown) }
                }
        }
    }

    /// Every `rick://` link: the Live Activity's, a notification's, a Home Screen quick action's and a search result's. `DeepLink` says where each leads.
    private func open(_ url: URL) { delegate.route(url) }

    /// Setup waits for the model and key to be read, since a model picked on the Mac may already make it unneeded. `-RickResetFirstRun YES` starts it again from the first step.
    private func showSetupIfNeeded() {
        let reset = UserDefaults.standard.bool(forKey: SetupProgress.resetKey)
        if reset { SetupProgress.reset() }
        guard app.sheet == nil, reset || SetupProgress.shouldShow(canRunTurn: app.settings.canRunTurn) else { return }
        app.sheet = .firstRun
    }
}
