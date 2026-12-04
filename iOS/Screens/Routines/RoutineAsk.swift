import RStore

/// What the person says to Rick about a routine, and the way to start saying it: a new chat with the words already in the composer.
enum RoutineAsk {
    static func change(_ routine: Routine) -> String {
        String(localized: "Change my routine \"\(routine.name)\" (id \(routine.id)): ", comment: "Starts a message to Rick asking for a change to a routine; the person finishes it. The arguments are the routine's name and id")
    }

    static func remove(_ routine: Routine) -> String {
        String(localized: "Remove my routine \"\(routine.name)\" (id \(routine.id)).", comment: "A message to Rick asking to remove a routine. The arguments are the routine's name and id")
    }

    static var make: String { String(localized: "Make me a routine that ", comment: "Starts a message to Rick asking for a new routine; the person finishes it") }
}

extension AppModel {
    /// Opens a new chat with `text` in its composer, for the person to finish and send. It is never sent for them.
    func startChat(asking text: String) {
        sheet = nil
        openSide = nil
        Task {
            if let id = await chats.newSideChat() { await thread.show(segment: id) } else { await thread.showMain() }
            thread.editRequest = ThreadModel.EditRequest(text: text)
        }
    }
}
