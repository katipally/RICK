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

@Generable
private struct CorrectionVerdict {
    @Guide(description: "True only when the message corrects the assistant's earlier action or says how it should behave from now on.")
    var isCorrection: Bool
    @Guide(description: "One short general rule for the assistant, written as an instruction, using only the user's words. Empty when isCorrection is false.")
    var lesson: String
}

/// After a reply, looks at the lasting facts the person stated about themselves. It reads only the person's own typed or spoken words, never a reply, a tool result or the screen,
/// and only Apple's model on this Mac (or patterns, when that model is not ready). A low-stakes fact is saved on its own when "Learn automatically" is on, and announced with Undo; any other waits for the person to say Yes.
/// A message that corrects Rick is also read by the Helpers model, when the person chose one, and kept as a lesson.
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
    private struct Learned { let fact: MemoryFact; let isLesson: Bool }
    /// What was learned in the current hour, so a run of saves is one notice.
    private var batch: [Learned] = []
    private var batchHour = 0
    private static let instructions = """
        Read what the user wrote and list lasting facts they stated about themselves: names, family, pets, home, work, tools, routines, preferences. \
        Write each as one short sentence starting with The user. Skip questions, requests, plans for today, opinions about this conversation, and anything about other topics or other people's secrets. \
        Never include passwords, keys, card numbers or other secrets. List nothing when there is nothing lasting.
        """
    private static let correctionInstructions = """
        Decide whether the user is correcting an assistant's earlier action or telling it how to behave next time. If so, write one short general rule as an instruction, for example: Ask which calendar before adding an event. \
        Use only the user's words. Skip one-off requests, questions, thanks and anything personal. Never include passwords, keys or other secrets.
        """

    init(core: RickCore) {
        self.core = core
        declinedFile = core.home.proactive.appendingPathComponent("declined-facts.json")
        declined = FIFOSet((try? JSONDecoder().decode([String].self, from: Data(contentsOf: declinedFile))) ?? [])
    }

    /// Looks at the words of a chat turn that just ended. `usedMemoryTools` is true when the reply already saved or forgot something.
    func consider(words: String, source: TurnSource, usedMemoryTools: Bool) {
        guard source.isChat, !usedMemoryTools, let store = core.toolSystem.memory else { return }
        let facts = (core.memorySuggestions || core.learnAutomatically) && MemorySuggestions.mayState(words)
        let correction = core.learnAutomatically && Lessons.mayCorrect(words)
        guard facts || correction else { return }
        let previous = task
        task = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let words = String(words.prefix(MemorySuggestions.maxCharacters))
            if facts { await self?.sort(words, store: store) }
            if correction { await self?.learnLesson(from: words) }
        }
    }

    /// Saves what is low-stakes when learning is on and offers the rest, if suggestions are on.
    private func sort(_ words: String, store: MemoryStore) async {
        let known = await store.facts()
        let found = await Self.extract(from: words) ?? MemorySuggestions.heuristic(from: words)
        guard !Task.isCancelled else { return }
        let fresh = MemorySuggestions.vet(found, from: words, known: known).filter { !declined.contains($0.fact.lowercased()) }
        let automatic = core.learnAutomatically ? fresh.filter { !MemorySuggestions.isSensitive($0.fact) } : []
        suggestions = core.memorySuggestions ? fresh.filter { suggestion in !automatic.contains { $0.id == suggestion.id } } : []
        var saved: [Learned] = []
        for item in automatic {
            do { saved.append(Learned(fact: try await store.remember(item.fact, source: item.source, origin: "chat"), isLesson: false)) }
            catch { RickLog.error("Could not save a learned fact: \(error.localizedDescription)") }
        }
        announce(saved)
    }

    /// Keeps a rule from a correction. Needs a Helpers model the person picked: with "Same as chat" there is none, and nothing is read.
    private func learnLesson(from words: String) async {
        guard Self.canSpendPower else { return }
        let local = core.deferredModel()
        guard let backend = await core.helpers(local: local.backend, localSeesImages: local.seesImages, choice: nil)(false) else { return }
        let onDevice = backend.provider == nil
        guard !onDevice || (AppleSystemModel.status.isAvailable && !FoundationChatModel.isRunning && OnDeviceGate.shared.isOpen) else { return }
        do {
            let session = LanguageModelSession(model: backend.model, instructions: Self.correctionInstructions)
            let verdict = try await session.respond(to: words, generating: CorrectionVerdict.self, options: backend.options(maximumResponseTokens: 160)).content
            guard verdict.isCorrection, !Task.isCancelled, let lesson = Lessons.vet(verdict.lesson, from: words),
                  !MemorySuggestions.isKnown(lesson.lesson, among: await core.lessons.facts()) else { return }
            announce([Learned(fact: try await core.lessons.remember(lesson.lesson, source: lesson.source, origin: "chat"), isLesson: true)])
        } catch {
            if onDevice { OnDeviceGate.shared.failed(error) }
            RickLog.info("Could not learn from a correction: \(error.localizedDescription)")
        }
    }

    /// One low-priority notice per hour, refreshed in place as more is learned. The proactive policy decides whether it shows as a pill or waits for "brief me".
    private func announce(_ saved: [Learned]) {
        guard !saved.isEmpty else { return }
        let hour = Int(Date.now.timeIntervalSince1970 / 3_600)
        if hour != batchHour { (batch, batchHour) = ([], hour) }
        batch += saved
        core.memoryChanges += 1
        let items = batch
        let title = items.count == 1 ? String(localized: "Learned: \(String(items[0].fact.text.prefix(90)))") : String(localized: "Learned \(items.count) things")
        let notice = Suggestion(id: "memory-learned-\(hour)", kind: .other, urgency: .low, confidence: 0.95, title: title,
                                detail: items.count == 1 ? nil : items.map { String($0.fact.text.prefix(90)) }.joined(separator: "\n"),
                                actions: [.init(id: "review", label: String(localized: "Review"), role: .primary), .init(id: "undo", label: String(localized: "Undo"))], pattern: "memory-learned")
        core.proactive.submit(notice) { [weak self] action in
            if action == "review" { await DeepLink.memory(fact: nil).show() } else { await self?.undo(items) }
        }
    }

    private func undo(_ items: [Learned]) async {
        for item in items {
            do { try await (item.isLesson ? core.lessons : core.toolSystem.memory)?.undoChange(to: item.fact.id) }
            catch { RickLog.error("Could not undo a learned memory: \(error.localizedDescription)") }
            if !item.isLesson { reject(item.fact.text) }
        }
        core.memoryChanges += 1
    }

    func accept(_ suggestion: MemorySuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
        guard let store = core.toolSystem.memory else { return }
        Task { [weak self] in
            do { try await store.remember(suggestion.fact, source: suggestion.source, origin: "chat") }
            catch { self?.error = error.localizedDescription }
        }
    }

    func decline(_ suggestion: MemorySuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
        reject(suggestion.fact)
    }

    /// Remembers that this fact is not wanted, so it is not offered or saved again.
    private func reject(_ fact: String) {
        declined.insert(fact.lowercased(), limit: Self.declinedLimit)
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

    /// Model reads wait out Low Power Mode and serious heat; patterns still find the plain facts.
    private static var canSpendPower: Bool {
        let system = ProcessInfo.processInfo
        return !system.isLowPowerModeEnabled && system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    /// Nil when Apple's model cannot answer now, so the caller falls back to patterns. An empty list means the model found nothing.
    private static func extract(from words: String) async -> [String]? {
        guard canSpendPower, AppleSystemModel.status.isAvailable, !FoundationChatModel.isRunning, OnDeviceGate.shared.isOpen else { return nil }
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
        do { return try await session.respond(to: words, generating: StatedFacts.self, options: GenerationOptions(maximumResponseTokens: 200)).content.facts }
        catch { OnDeviceGate.shared.failed(error); return nil }
    }
}
