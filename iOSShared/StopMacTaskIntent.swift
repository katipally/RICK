import AppIntents

/// The Stop button on a task's Live Activity. The system runs a `LiveActivityIntent` in the app's own process, so `perform` is the app's stop path and the widget extension only needs the type.
struct StopMacTaskIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Mac task"
    static let isDiscoverable = false

    @Parameter(title: "Task") var taskID: String

    init() {}

    init(taskID: String) { self.taskID = taskID }

    func perform() async throws -> some IntentResult {
        #if !RICK_WIDGET
        let task = taskID
        await TaskActivityCenter.pressing(.stop) { await TaskActivityCenter.stop(task) }
        #endif
        return .result()
    }
}
