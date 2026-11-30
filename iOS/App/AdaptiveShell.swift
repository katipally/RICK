import RBrowser
import RDesign
import SwiftUI

/// The app's root layout: the main chat is home, the sidebar beside it or beneath the sliding page card, and the pages, sheets and first-run cover the models ask for.
/// Width decides the shape, so rotation and split view change it mid-interaction; every piece of state it moves lives in the models.
struct AdaptiveShell: View {
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// True from the browser sheet opening until it has fully left, so the keep-alive never takes the web view while the sheet animates out.
    @State private var browserSheetShown = false
    /// Set by setup's "Open Rick settings": the push waits for the cover to leave, since one made while it leaves is dropped.
    @State private var settingsAfterSetup = false

    var body: some View {
        @Bindable var app = app
        Group {
            if sizeClass == .regular {
                NavigationSplitView(columnVisibility: columns) {
                    SidebarScreen()
                } detail: {
                    pages
                }
            } else {
                PushCardShell { pages }
            }
        }
        .onChange(of: sizeClass) { app.openSide = nil }
        .background {
            if let browser = app.browser, browser.isOpen, !browserSheetShown { BrowserKeepAlive(browser: browser.browser) }
        }
        .onChange(of: app.sheet) { if app.sheet == .browser { browserSheetShown = true } }
        .sensoryFeedback(RickHaptic.push, trigger: app.picks)
        .onAppear { LaunchSignpost.endFrame() }
        .sheet(item: sheet, onDismiss: { browserSheetShown = false; app.sheetDismissed() }) { sheetContent($0) }
        .fullScreenCover(isPresented: firstRun, onDismiss: openSettingsAfterSetup) { FirstRunScreen(opensSettings: $settingsAfterSetup) }
        .fullScreenCover(isPresented: viewing) { ViewerScreen() }
    }

    private var pages: some View {
        @Bindable var app = app
        return NavigationStack(path: $app.route) {
            HomeScreen()
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: AppModel.Route.self) { route in
                    switch route {
                    case .settings: SettingsScreen()
                    }
                }
        }
    }

    /// Wide layouts keep the sidebar as a column, and the header's button shows and hides it.
    private var columns: Binding<NavigationSplitViewVisibility> {
        Binding { app.showsSidebar ? .all : .detailOnly } set: { app.showsSidebar = $0 != .detailOnly }
    }

    private var sheet: Binding<AppModel.Sheet?> {
        Binding { app.sheet == .firstRun ? nil : app.sheet } set: { app.sheet = $0 }
    }

    private var viewing: Binding<Bool> {
        Binding { app.viewer.isOpen } set: { if !$0 { app.viewer.close() } }
    }

    private var firstRun: Binding<Bool> {
        Binding { app.sheet == .firstRun } set: { if !$0, app.sheet == .firstRun { app.sheet = nil } }
    }

    private func openSettingsAfterSetup() {
        guard settingsAfterSetup else { return }
        settingsAfterSetup = false
        if app.route.last != .settings { app.route.append(.settings) }
    }

    @ViewBuilder
    private func sheetContent(_ sheet: AppModel.Sheet) -> some View {
        switch sheet {
        case .yourMac: YourMacSheet()
        case .macWork(let task): MacWorkSheet(task: task)
        case .approval(let id): ApprovalSheet(approvalID: id)
        case .routine(let id): RoutineSheet(routineID: id)
        case .rickPanel: RickPanel().presentationBackground(Color.rickSolid).presentationDragIndicator(.visible)
        case .browser: BrowserSheet()
        case .voice: VoiceScreen()
        case .firstRun: EmptyView()
        }
    }
}
