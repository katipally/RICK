import Foundation
import FoundationModels

/// A provider's own server-side block (Anthropic's `server_tool_use` and `tool_search_tool_result`) kept whole as JSON in the signature of a reasoning entry, so a reply replays it unchanged beside the call it came with.
public enum ServerBlock {
    /// Starts the signature of such an entry.
    public static let mark = "server_block:"

    static func json(_ entry: Transcript.Entry) -> [String: Any]? {
        guard case .reasoning(let item) = entry, let signature = item.signature, signature.starts(with: Data(mark.utf8)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: signature.dropFirst(mark.utf8.count))) as? [String: Any]
    }

    private static func references(_ block: [String: Any]) -> [String] {
        ((block["content"] as? [String: Any])?["tool_references"] as? [[String: Any]])?.compactMap { $0["tool_name"] as? String } ?? []
    }

    /// The tools the searches in `entries` found, which the API expands into the request's context wherever a `tool_reference` of them stands. O(blocks).
    public static func discovered(in entries: some Sequence<Transcript.Entry>) -> Set<String> {
        entries.reduce(into: []) { $0.formUnion(json($1).map(references) ?? []) }
    }

    /// The entries of `dropped` that must outlive a fold: each search with its result when `kept` calls a tool the search found, in their order.
    /// The API expands a tool from the `tool_reference` of its search wherever the history holds one, and a result never stands without its search, so a kept call keeps the pair it came from. Source: platform.claude.com tool-search-tool, 2026-11-18. O(entries).
    public static func pinned(from dropped: some Sequence<Transcript.Entry>, keeping kept: some Sequence<Transcript.Entry>) -> [Transcript.Entry] {
        var called: Set<String> = []
        for case .toolCalls(let calls) in kept { called.formUnion(calls.map(\.toolName)) }
        guard !called.isEmpty else { return [] }
        let blocks = dropped.compactMap { entry in json(entry).map { (entry: entry, block: $0) } }
        let searches = Set(blocks.compactMap { item -> String? in
            guard let id = item.block["tool_use_id"] as? String, references(item.block).contains(where: called.contains) else { return nil }
            return id
        })
        return blocks.filter { searches.contains(($0.block["tool_use_id"] ?? $0.block["id"]) as? String ?? "") }.map(\.entry)
    }
}
