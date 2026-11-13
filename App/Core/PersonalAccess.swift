import Foundation
import RHome
import RSources
import RTools

extension RickCore {
    /// What the `personal` tool may read when the turn runs where `leavesMac` says: the sources that are on, and off this Mac only those the person allowed or asked to be asked about.
    func personalAccess(leavesMac: Bool) -> PersonalAccess {
        let s = settingsFile.value
        let readable = s.sources.readable(leavesMac: leavesMac, askedFirst: true)
        let asking = leavesMac ? Set(PersonalSource.allCases.map(\.origin).filter { s.sources.access($0) == .ask }) : []
        return PersonalAccess(readable: readable, asking: asking)
    }

    /// The people and places `words` name that Rick knows, in at most `characters`, or nil. Nothing is asked here, so a source set to ask stays out when the turn leaves this Mac.
    func personalAbout(_ words: String, leavesMac: Bool, characters: Int) async -> String? {
        let s = settingsFile.value
        guard s.sources.graph, let sources, !words.isEmpty else { return nil }
        let allowed = s.sources.readable(leavesMac: leavesMac, askedFirst: false)
        return await sources.about(words, allowed: allowed, characters: characters)
    }
}
