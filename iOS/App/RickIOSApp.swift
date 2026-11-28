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

    private static let firstRunKey = "rick.firstRunShown"

    init() {
        LaunchSignpost.begin()
        ChatLayoutConstants.readableWidth = ChatTheme.readableWidth
        _app = State(initialValue: AppModel { try await AppEnvironment.shared.services() })
    }

    var body: some Scene {
        WindowGroup {
            AdaptiveShell()
                .environment(app)
                .environment(\.attachmentStore, attachments)
                .environment(\.attachmentFetcher, blobs)
                .rickAppearance()
                .task {
                    showFirstRunOnce()
                    delegate.app = app
                    await app.bootstrap()
                    shareIngest.follow(app)
                    TaskActivityCenter.follow(app.work)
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

    /// `-RickResetFirstRun YES` shows it once more.
    private func showFirstRunOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.firstRunKey) || defaults.bool(forKey: "RickResetFirstRun") else { return }
        app.sheet = .firstRun
        defaults.set(true, forKey: Self.firstRunKey)
    }
}
