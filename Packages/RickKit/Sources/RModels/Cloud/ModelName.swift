import Foundation

/// A model id read as a person would say it: `claude-sonnet-5-5` is "Sonnet 5.5", and OpenRouter's `openai/gpt-6.1-sol` is "GPT-6.1 Sol" from "OpenAI".
/// An id that gives nothing to show comes back unchanged. O(n) in the id's length.
public struct ModelName: Hashable, Sendable {
    public let title: String
    /// The part before the last `/`, as OpenRouter ids carry the maker.
    public let vendor: String?

    public init(_ id: String) {
        var path = id.split(separator: "/")
        let name = path.popLast().map(String.init) ?? ""
        vendor = path.first.map { CloudProvider(rawValue: $0.lowercased())?.company ?? Self.capitalized(String($0)) }
        title = Self.words(name).joined(separator: " ").nilIfEmpty ?? id
    }

    private static let acronyms: Set<String> = ["gpt"]

    private static func words(_ name: String) -> [String] {
        let tokens = name.split { "-_: ".contains($0) }.map(String.init)
        // `claude-3-5-sonnet` keeps its name because "3.5 Sonnet" alone says nothing; `claude-sonnet-5-5` does not need it.
        let first = tokens.count > 1 && tokens[0].lowercased() == "claude" && tokens[1].first?.isLetter == true ? 1 : 0
        var words: [String] = []
        for (index, token) in tokens.enumerated() where index >= first {
            if let last = words.last, token.first?.isNumber == true {
                if acronyms.contains(last.lowercased()) { words[words.count - 1] = last.uppercased() + "-" + token; continue }
                // Dated ids such as `-2024-12-17` keep their parts apart.
                let isSmall: (String) -> Bool = { $0.count <= 2 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
                if isSmall(token), isSmall(tokens[index - 1]), index < 2 || !tokens[index - 2].allSatisfy(\.isNumber) { words[words.count - 1] = last + "." + token; continue }
            }
            words.append(acronyms.contains(token.lowercased()) ? token.uppercased() : size(token) ?? capitalized(token))
        }
        return words
    }

    /// Parameter counts and windows such as `8b` or `128k` read better in capitals.
    private static func size(_ token: String) -> String? { token.wholeMatch(of: /\d+(\.\d+)?[bBkKmM]/) != nil ? token.uppercased() : nil }

    private static func capitalized(_ token: String) -> String {
        token.contains(where: \.isUppercase) || token.first?.isLetter != true ? token : token.prefix(1).uppercased() + token.dropFirst()
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension ListedModel {
    public var name: ModelName { ModelName(id) }
}

extension CloudProvider {
    /// What the picker shows first and what it keeps below. `recommended` are the built-in names the provider actually lists, in the built-in
    /// order, taking their details from the listing; `others` is the rest of the listing in its own order, each id once. O(n) with a Set.
    public func sections(of listed: [ListedModel]) -> (recommended: [ListedModel], others: [ListedModel]) {
        var first: [String: ListedModel] = [:]
        for model in listed where first[model.id] == nil { first[model.id] = model }
        let recommended = models.compactMap { first[$0] }
        var shown = Set(recommended.map(\.id))
        let others = listed.filter { shown.insert($0.id).inserted }
        return (recommended, others)
    }
}
