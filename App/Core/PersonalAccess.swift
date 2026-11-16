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
    /// Taken on the main actor, it reads no main-actor state when it runs.
    func personalAbout() -> @Sendable (_ words: String, _ leavesMac: Bool, _ characters: Int) async -> String? {
        let (s, service) = (settingsFile.value.sources, sources)
        return { words, leavesMac, characters in
            guard s.graph, let service, !words.isEmpty else { return nil }
            return await service.about(words, allowed: s.readable(leavesMac: leavesMac, askedFirst: false), characters: characters)
        }
    }
}
