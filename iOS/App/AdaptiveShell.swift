import RDesign
import SwiftUI

/// The app's root layout: the main chat is home, the sidebar beside it or beneath the sliding page card, and the pages, sheets and first-run cover the models ask for.
/// Width decides the shape, so rotation and split view change it mid-interaction; every piece of state it moves lives in the models.
struct AdaptiveShell: View {
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass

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
        .sensoryFeedback(RickHaptic.push, trigger: app.picks)
        .onAppear { LaunchSignpost.endFrame() }
        .sheet(item: sheet, onDismiss: app.sheetDismissed) { sheetContent($0) }
        .fullScreenCover(isPresented: firstRun) { FirstRunScreen() }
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

    @ViewBuilder
    private func sheetContent(_ sheet: AppModel.Sheet) -> some View {
        switch sheet {
        case .yourMac: YourMacSheet()
        case .macWork(let task): MacWorkSheet(task: task)
        case .approval(let id): ApprovalSheet(approvalID: id)
        case .routine(let id): RoutineSheet(routineID: id)
        case .rickPanel: RickPanel().presentationBackground(Color.rickSolid).presentationDragIndicator(.visible)
        case .firstRun: EmptyView()
        }
    }
}
