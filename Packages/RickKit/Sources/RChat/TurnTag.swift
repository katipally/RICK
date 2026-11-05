/// The turn and model round that work in progress belongs to. Log lines carry it so a latency report can join them exactly instead of by order.
public struct TurnTag: Sendable, Equatable {
    @TaskLocal public static var current: TurnTag?

    public var turn: String?
    public var round: Int?

    public init(turn: String? = nil, round: Int? = nil) { self.turn = turn; self.round = round }

    /// `, turn <id>` and `, round <n>` for whatever is known, to end a log line with. Empty outside a turn.
    public var suffix: String { (turn.map { ", turn \($0)" } ?? "") + (round.map { ", round \($0)" } ?? "") }

    public static var logSuffix: String { current?.suffix ?? "" }
}
