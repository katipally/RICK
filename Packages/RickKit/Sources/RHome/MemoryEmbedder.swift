import Foundation
import NaturalLanguage
import os

/// Turns text into a vector. `revision` names the model, so vectors from a different model are never compared with these.
public struct MemoryEmbedder: Sendable {
    public let revision: String
    let embed: @Sendable (String) -> [Float]?

    public init(revision: String, embed: @escaping @Sendable (String) -> [Float]?) {
        self.revision = revision
        self.embed = embed
    }

    /// Apple's on-device sentence embedding for the user's language, else English; nil when this Mac has neither.
    /// The model loads on first use, not here.
    public static func system(language: NLLanguage = NLLanguage(rawValue: Locale.current.language.languageCode?.identifier ?? "en")) -> MemoryEmbedder? {
        guard let language = [language, .english].first(where: { !NLEmbedding.supportedSentenceEmbeddingRevisions(for: $0).isEmpty }) else { return nil }
        let model = SentenceModel.shared(language)
        let revision = "nl-sentence-\(language.rawValue)-r\(NLEmbedding.currentSentenceEmbeddingRevision(for: language))"
        return MemoryEmbedder(revision: revision) { text in model.vector(for: text)?.map { Float($0) } }
    }
}

/// `NLEmbedding` is not documented as thread safe and its first use runs a one-time Apple initializer that crashes when two threads race it, so every load and vector call runs on one serial queue. One model per language is shared by every embedder, so that queue covers every store that embeds.
/// A caller waits its turn on its own thread: no lock is held across the call, and nothing on the queue calls back into it, so it cannot deadlock.
private final class SentenceModel: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "com.katipally.rick.sentence-embedding", qos: .utility)
    private static let models = OSAllocatedUnfairLock(initialState: [NLLanguage: SentenceModel]())

    static func shared(_ language: NLLanguage) -> SentenceModel {
        models.withLock { models in
            if let model = models[language] { return model }
            let model = SentenceModel(language)
            models[language] = model
            return model
        }
    }

    private let language: NLLanguage
    private var loaded = false
    private var embedding: NLEmbedding?
    /// A turn asks for the same words once per store that searches (facts, lessons) and once more for what it recalls, each a 20 to 50 ms wait on the one queue. The vector of a text never changes, so it is made once.
    private let made = Memo<String, [Double]?>(limit: 32)

    init(_ language: NLLanguage) { self.language = language }

    func vector(for text: String) -> [Double]? {
        made.value(for: text) {
            // Asked again once the queue is reached: a caller that started at the same moment may have made it while this one waited.
            Self.queue.sync {
                made.value(for: text) {
                    if !loaded { embedding = NLEmbedding.sentenceEmbedding(for: language); loaded = true }
                    return embedding?.vector(for: text)
                }
            }
        }
    }
}
