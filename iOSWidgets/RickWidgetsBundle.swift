import SwiftUI
import WidgetKit

@main
struct RickWidgetsBundle: WidgetBundle {
    var body: some Widget {
        MacTaskActivity()
        AskRickWidget()
        TalkControl()
        NewChatControl()
    }
}
