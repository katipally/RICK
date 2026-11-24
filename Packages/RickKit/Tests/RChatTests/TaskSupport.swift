import Foundation
import RStore
@testable import RChat

func openJournal(in directory: URL) async throws -> AgentTaskJournal {
    AgentTaskJournal(store: TaskStore(database: try await RickDatabase.open(directory: directory)))
}
