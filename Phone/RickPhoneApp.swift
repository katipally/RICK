import RLink
import SwiftUI
import UIKit
import UserNotifications

@main
struct RickPhoneApp: App {
    @UIApplicationDelegateAdaptor private var delegate: PushDelegate
    @State private var model = PhoneModel.shared
    @State private var activity = ActivityController()
    @Environment(\.scenePhase) private var phase

    init() {
        ApprovalBridge.answer = { id, allow in await PhoneModel.shared.answer(approval: id, allow: allow) }
    }

    private struct Shown: Hashable {
        let state: RunActivity?
        let connected: Bool
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .onOpenURL { url in Task { try? await model.pair(with: url.absoluteString) } }
                .onChange(of: phase, initial: true) { _, now in
                    if now == .active { model.start() } else if now == .background { model.stop() }
                }
                .task(id: Shown(state: model.activity, connected: phase == .active && model.link.isOnline)) {
                    await activity.show(model.activity, connected: phase == .active && model.link.isOnline)
                }
                .task(id: model.mac?.macID) {
                    delegate.model = model
                    if model.mac != nil { activity.listen { live, start in Task { @MainActor in model.registerPush(liveActivity: live, start: start) } } }
                    #if DEBUG
                    let code = ProcessInfo.processInfo.environment["RICK_PAIR"]
                    if model.mac != nil, let text = ProcessInfo.processInfo.environment["RICK_SEND"] { try? await Task.sleep(for: .seconds(2)); await model.send(text) }
                    if model.mac != nil, code == nil { await delegate.askForAlerts() }
                    if let code, model.mac == nil || ProcessInfo.processInfo.environment["RICK_REPAIR"] != nil { do { try await model.pair(with: code) } catch { NSLog("pair failed: %@", "\(error)") } }
                    #else
                    if model.mac != nil { await delegate.askForAlerts() }
                    #endif
                }
        }
    }
}

/// Alerts need Apple's push registration. A build without the push entitlement simply never receives a token, and the phone says nothing is wrong: the link still works.
final class PushDelegate: NSObject, UIApplicationDelegate, @unchecked Sendable {
    @MainActor weak var model: PhoneModel?

    /// Asked once a Mac is paired, so the first thing the person sees is not a permission prompt.
    @MainActor func askForAlerts() async {
        let granted = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        model?.registerPush(token: nil, allowed: granted)
        if granted == true { UIApplication.shared.registerForRemoteNotifications() }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in model?.registerPush(token: token, allowed: true) }
    }
}
