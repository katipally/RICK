import RChat
import REngine
import RModels
import RStore
import RTools

extension RickCore {
    /// The one place a turn and a card's tap build the service behind `schedule`. `attended` is what starts a routine now, which only a turn with the person in it has.
    func scheduleService(waits: WaitStore, taskID: TaskID?, attended: (any TaskDelegating)? = nil) -> ScheduleService {
        ScheduleService(waits: waits, routines: routineStore, tasks: taskStore, taskID: taskID, attended: attended, files: routineFiles)
    }

    /// What a card's tap runs through: the chat's tools, built around the trace the tap makes, so the gate that classifies, asks and audits the model's calls does the same for the tap.
    /// A tool a card should reach is added here; it must be one that is built without a turn.
    var cardActions: CardActions {
        var system = toolSystem
        system.selfControl = RickSelfControl(core: self)
        system.searchPath = { [weak self] in await self?.router().searchPath(key: TavilySearch.stored()) ?? .unavailable(reason: "") }
        let (reachable, approver, schedule) = (system, approver, scheduleService(waits: waitStore, taskID: nil))
        return CardActions { trace in
            RickTools.make(reachable, approver: approver, trace: trace, caller: "chat") + RickTools.automation(reachable, approver: approver, trace: trace, caller: "chat")
                + RickTools.selfControl(reachable, approver: approver, trace: trace, caller: "chat")
                + [schedule.tool(approver: approver, trace: trace, system: reachable, userWords: "", readOnly: false, caller: "chat")]
        }
    }
}
