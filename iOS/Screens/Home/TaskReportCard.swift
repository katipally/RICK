import RCore
import RDesign
import SwiftUI

/// The line the Mac's work leaves when a task ends: "Rick finished Invoice summary for October". A tap opens the task.
struct TaskReportCard: View {
    let taskID: TaskID
    let text: String
    @Environment(AppModel.self) private var app

    var body: some View {
        Button { app.sheet = .macWork(taskID) } label: {
            Text(verbatim: text)
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Opens the task"))
    }
}
