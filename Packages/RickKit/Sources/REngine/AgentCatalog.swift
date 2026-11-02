import Foundation
import RAgents
import RHome

/// The external agents this build can start. Empty means `--agent` is refused; the app fills it with the installed CLIs' adapters.
public struct AgentCatalog: Sendable {
    var adapters: [AgentKind: any AgentAdapter] = [:]
    var ledger: AgentLedger?

    public init() {}

    /// Claude Code and Codex, found when used. `rick` is the command line tool Claude Code launches to reach the approval gate.
    public static func live(home: RickHome, rick: URL?) -> AgentCatalog {
        var catalog = AgentCatalog()
        let ledger = AgentLedger(home: home)
        catalog.ledger = ledger
        catalog.adapters = [.claude: ClaudeAdapter(home: home, rick: rick, ledger: ledger), .codex: CodexAdapter(ledger: ledger)]
        return catalog
    }

    /// Tests supply fake adapters.
    public static func fake(_ adapters: [AgentKind: any AgentAdapter], ledger: AgentLedger? = nil) -> AgentCatalog {
        var catalog = AgentCatalog()
        catalog.adapters = adapters; catalog.ledger = ledger
        return catalog
    }

    func checks() async -> [DoctorCheck] {
        await withTaskGroup(of: (AgentKind, AgentProbe).self) { group in
            for (kind, adapter) in adapters { group.addTask { (kind, await adapter.probe()) } }
            var probes: [AgentKind: AgentProbe] = [:]
            for await (kind, probe) in group { probes[kind] = probe }
            return AgentKind.allCases.compactMap { kind in probes[kind].map { DoctorCheck(kind.rawValue, $0.installed && $0.loggedIn != false ? .ok : .warn, $0.detail) } }
        }
    }
}
