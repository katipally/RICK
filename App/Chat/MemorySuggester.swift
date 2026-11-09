import Foundation
import FoundationModels
import Observation
import RChat
import RHome

@Generable
private struct StatedFacts {
    @Guide(description: "Lasting facts the user stated about themselves, each one short sentence starting with The user. Empty when there are none.", .maximumCount(MemorySuggestions.limit))
    var facts: [String]
}

/// After a reply, offers to remember lasting facts the person stated about themselves. It reads only the person's own typed or spoken words, never a reply, a tool result or the screen,
/// and only Apple's model on this Mac (or patterns, when that model is not ready). Nothing is saved until the person says Yes.
@MainActor @Observable
final class MemorySuggester {
    private(set) var suggestions: [MemorySuggestion] = []
    /// Why the last Yes did not save, in words for the person.
    private(set) var error: String?
    private let core: RickCore
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Facts the person said No to, kept in `declined-facts.json` under `~/.rick/proactive`, so the same one is not offered again after a relaunch.
    @ObservationIgnored private(set) var declined: FIFOSet
    @ObservationIgnored private let declinedFile: URL
    private static let declinedLimit = 100
    private static let instructions = """
        Read what the user wrote and list lasting facts they stated about themselves: names, family, pets, home, work, tools, routines, preferences. \
        Write each as one short sentence starting with The user. Skip questions, requests, plans for today, opinions about this conversation, and anything about other topics or other people's secrets. \
        Never include passwords, keys, card numbers or other secrets. List nothing when there is nothing lasting.
        """

    init(core: RickCore) {
        self.core = core
        declinedFile = core.home.proactive.appendingPathComponent("declined-facts.json")
        declined = FIFOSet((try? JSONDecoder().decode([String].self, from: Data(contentsOf: declinedFile))) ?? [])
    }

    /// Looks at the words of a chat turn that just ended. `usedMemoryTools` is true when the reply already saved or forgot something.
    func consider(words: String, source: TurnSource, usedMemoryTools: Bool) {
        guard core.memorySuggestions, source.isChat, !usedMemoryTools, let store = core.toolSystem.memory, MemorySuggestions.mayState(words) else { return }
        task = Task { [weak self] in
            let known = await store.facts()
            let words = String(words.prefix(MemorySuggestions.maxCharacters))
            let found = await Self.extract(from: words) ?? MemorySuggestions.heuristic(from: words)
            guard let self, !Task.isCancelled else { return }
            suggestions = MemorySuggestions.vet(found, from: words, known: known).filter { !declined.contains($0.fact.lowercased()) }
        }
    }

    func accept(_ suggestion: MemorySuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
        guard let store = core.toolSystem.memory else { return }
        Task { [weak self] in
            do { try await store.remember(suggestion.fact, source: suggestion.source) }
            catch { self?.error = error.localizedDescription }
        }
    }

    func decline(_ suggestion: MemorySuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
        declined.insert(suggestion.fact.lowercased(), limit: Self.declinedLimit)
        do {
            try FileManager.default.createDirectory(at: declinedFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(declined.elements).write(to: declinedFile, options: .atomic)
        } catch { RickLog.error("Could not save declined memory suggestions: \(error.localizedDescription)") }
    }

    /// Drops what is offered and stops looking: the next message was sent, the chat changed, or the data is being erased.
    func clear() {
        task?.cancel(); task = nil
        suggestions = []
        error = nil
    }

    /// Nil when Apple's model cannot answer now, so the caller falls back to patterns. An empty list means the model found nothing.
    private static func extract(from words: String) async -> [String]? {
        guard AppleSystemModel.status.isAvailable, !FoundationChatModel.isRunning, OnDeviceGate.shared.isOpen else { return nil }
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
        do { return try await session.respond(to: words, generating: StatedFacts.self, options: GenerationOptions(maximumResponseTokens: 200)).content.facts }
        catch { OnDeviceGate.shared.failed(error); return nil }
    }
}
