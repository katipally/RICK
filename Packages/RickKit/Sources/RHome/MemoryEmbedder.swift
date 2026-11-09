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

    /// The unit vector of `text`, nil when the model has none for it.
    public func unitVector(for text: String) -> [Float]? { embed(text).flatMap(MemoryVectors.unit) }

    /// Apple's on-device sentence embedding for the user's language, else English; nil when this Mac has neither.
    /// The model loads on first use, not here.
    public static func system(language: NLLanguage = NLLanguage(rawValue: Locale.current.language.languageCode?.identifier ?? "en")) -> MemoryEmbedder? {
        guard let language = [language, .english].first(where: { !NLEmbedding.supportedSentenceEmbeddingRevisions(for: $0).isEmpty }) else { return nil }
        let model = SentenceModel.shared(language)
        let revision = "nl-sentence-\(language.rawValue)-r\(NLEmbedding.currentSentenceEmbeddingRevision(for: language))"
        return MemoryEmbedder(revision: revision) { text in model.vector(for: text)?.map { Float($0) } }
    }
}

/// `NLEmbedding` is not documented as thread safe, so one lock serializes every call. One model per language is shared by every embedder, so that lock covers the memory store and the timeline together.
private final class SentenceModel: @unchecked Sendable {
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
    private let lock = NSLock()
    private var loaded = false
    private var embedding: NLEmbedding?

    init(_ language: NLLanguage) { self.language = language }

    func vector(for text: String) -> [Double]? {
        lock.withLock {
            if !loaded { embedding = NLEmbedding.sentenceEmbedding(for: language); loaded = true }
            return embedding?.vector(for: text)
        }
    }
}
