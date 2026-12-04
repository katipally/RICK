import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RModels
import RTools

@Generable private struct NativeQuery { var query: String }

private final class NativeProbe: Tool, @unchecked Sendable {
    typealias Arguments = NativeQuery
    let name: String
    let description = "Looks something up."
    init(_ name: String) { self.name = name }
    func call(arguments: NativeQuery) async throws -> String { "RESULT" }
}

private let searchInput = ["query": "mail"]
nonisolated(unsafe) private let searchResult: [String: Any] = ["type": "tool_search_tool_search_result", "tool_references": [["type": "tool_reference", "tool_name": "mail"]]]

/// A round where the server searched the deferred tools and the model then called the one it found.
private func searchRound() -> [String] {
    sse([["type": "message_start", "message": ["usage": ["input_tokens": 10]]],
         ["type": "content_block_start", "index": 0, "content_block": ["type": "server_tool_use", "id": "srvtoolu_1", "name": "tool_search_tool_bm25", "input": [String: String]()]],
         ["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": #"{"query":"#]],
         ["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": #""mail"}"#]],
         ["type": "content_block_stop", "index": 0],
         ["type": "content_block_start", "index": 1, "content_block": ["type": "tool_search_tool_result", "tool_use_id": "srvtoolu_1", "content": searchResult]],
         ["type": "content_block_stop", "index": 1],
         ["type": "content_block_start", "index": 2, "content_block": ["type": "tool_use", "id": "toolu_1", "name": "mail", "input": [String: String]()]],
         ["type": "content_block_delta", "index": 2, "delta": ["type": "input_json_delta", "partial_json": #"{"query":"a"}"#]],
         ["type": "content_block_stop", "index": 2],
         ["type": "message_delta", "delta": ["stop_reason": "tool_use"], "usage": ["output_tokens": 20]]])
}

private func stripped(_ value: Any) -> Any {
    switch value {
    case let object as [String: Any]: object.filter { $0.key != "cache_control" }.mapValues(stripped)
    case let list as [Any]: list.map(stripped)
    default: value
    }
}

private func bytes(_ value: Any?) throws -> Data { try JSONSerialization.data(withJSONObject: stripped(value as Any), options: [.sortedKeys, .fragmentsAllowed]) }

private func types(_ message: [String: Any]) -> [String?] { (message["content"] as? [[String: Any]])?.map { $0["type"] as? String } ?? [] }

private func tools(_ names: String...) -> [any Tool] { names.map { NativeProbe($0) } }

private func names(_ body: [String: Any]) -> [String] { (body["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? [] }

/// Two rounds through the real loop: the search and the call, then the answer.
private func searchedBodies(_ list: [any Tool]) async throws -> [[String: Any]] {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return StubCloud.Reply(chunks: seen.count == 1 ? searchRound() : claudeText("done"))
    }
    _ = try await runCloud(cloudLoop(claudeModel(session, key: key, ttl: .hour), tools: list))
    return seen.requests.map(\.body)
}

@Suite(.serialized) struct NativeToolSearchTests {
    @Test func everyToolOutsideTheCoreIsDeferredAndTheServerSearchStandsAfterTheCore() async throws {
        let body = try #require(try await searchedBodies(tools("files", "mail", "notify")).first)
        let list = try #require(body["tools"] as? [[String: Any]])
        #expect(names(body) == ["files", "tool_search_tool_bm25", "mail", "notify"], "The core tools first, then the search, then the deferred tools in the order given")
        #expect(list.map { $0["defer_loading"] as? Bool } == [nil, nil, true, true])
        #expect(list[1]["type"] as? String == "tool_search_tool_bm25_20251119")
        #expect(list.map { $0["cache_control"] != nil } == [false, true, false, false], "A deferred tool cannot carry the mark, so the last tool that is not deferred does")
    }

    @Test func theToolsBlockIsTheSameBytesBeforeAndAfterADeferredToolIsFound() async throws {
        let bodies = try await searchedBodies(tools("files", "mail", "notify"))
        try #require(bodies.count == 2)
        #expect(try bytes(bodies[1]["tools"]) == bytes(bodies[0]["tools"]))
        #expect(try JSONSerialization.data(withJSONObject: bodies[1]["tools"] as Any, options: .sortedKeys) == JSONSerialization.data(withJSONObject: bodies[0]["tools"] as Any, options: .sortedKeys), "Even the cache marks match")
    }

    @Test func theServerBlocksAreReplayedInThePlaceAndFormTheyCameIn() async throws {
        let bodies = try await searchedBodies(tools("files", "mail"))
        let messages = try #require(bodies[1]["messages"] as? [[String: Any]])
        #expect(types(messages[1]) == ["server_tool_use", "tool_search_tool_result", "tool_use"])
        let blocks = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(try bytes(blocks[0]) == bytes(["type": "server_tool_use", "id": "srvtoolu_1", "name": "tool_search_tool_bm25", "input": searchInput] as [String: Any]))
        #expect(try bytes(blocks[1]) == bytes(["type": "tool_search_tool_result", "tool_use_id": "srvtoolu_1", "content": searchResult] as [String: Any]))
        #expect(blocks[0]["cache_control"] == nil && blocks[1]["cache_control"] == nil)
        #expect(types(messages[2]) == ["tool_result"], "No result is returned for the server's own call")
    }

    @Test func findIsPartOfTheCachedCorePrefixAndTheSearchStandsRightAfterIt() async throws {
        let body = try #require(try await searchedBodies(tools("files", "find", "mail")).first)
        let list = try #require(body["tools"] as? [[String: Any]])
        #expect(names(body) == ["files", "find", "tool_search_tool_bm25", "mail"])
        #expect(list.map { $0["defer_loading"] as? Bool } == [nil, nil, nil, true])
        #expect(list.map { $0["cache_control"] != nil } == [false, false, true, false], "The mark sits on the search, behind every core tool")
    }

    @Test func aNewlyConnectedServersToolsJoinAtTheEndAndChangeNoByteBeforeThem() async throws {
        let before = try #require(try await searchedBodies(tools("files", "find", "mail")).first)
        let after = try #require(try await searchedBodies(tools("files", "find", "mail", "mcp_github_issue")).first)
        let (old, new) = (try #require(before["tools"] as? [[String: Any]]), try #require(after["tools"] as? [[String: Any]]))
        #expect(try JSONSerialization.data(withJSONObject: Array(new.prefix(old.count)), options: .sortedKeys) == JSONSerialization.data(withJSONObject: old, options: .sortedKeys), "Every tool before the new one is the same bytes, the cache mark included")
        #expect(names(after) == names(before) + ["mcp_github_issue"] && new.last?["defer_loading"] as? Bool == true)
    }

    @Test func aListWithOnlyDeferredOrOnlyCoreToolsIsNotSplit() async throws {
        for list in [tools("mail", "notify"), tools("files", "shell")] {
            let body = try #require(try await searchedBodies(list).first)
            #expect(!names(body).contains("tool_search_tool_bm25") && (body["tools"] as? [[String: Any]])?.allSatisfy { $0["defer_loading"] == nil } == true, "The API refuses a request whose tools are all deferred")
        }
    }

    @Test func aModelThatDoesNotDeferSendsEveryToolInFullWithNoSearch() async throws {
        let key = freshKey(), seen = Seen()
        let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("done")) }
        var model = claudeModel(session, key: key)
        model.defers = false
        _ = try await runCloud(cloudLoop(model, tools: tools("web", "chat_search", "mac")))
        let body = try #require(seen.requests.first?.body)
        #expect(names(body) == ["web", "chat_search", "mac"] && (body["tools"] as? [[String: Any]])?.allSatisfy { $0["defer_loading"] == nil } == true)
    }

    @Test func theServerBlocksSurviveBeingSavedAndReplayedNextTurn() async throws {
        let key = freshKey(), seen = Seen()
        let script = [searchRound(), claudeText("Done."), claudeText("Again.")]
        let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: script[min(seen.count - 1, script.count - 1)]) }
        var backend = LocalBackend(model: claudeModel(session, key: key, ttl: .hour), contextSize: 200_000, tokenCount: { _, _ in 0 })
        backend.provider = "Anthropic"
        let chat = FoundationChatModel(backend: backend, tools: tools("files", "mail"), trace: ToolTrace())
        func run(_ messages: [NeutralMessage]) async -> Reply {
            let engine = ChatEngine(model: chat)
            var reply = Reply()
            for await event in engine.run(ModelRequest(system: "You are Rick.", messages: messages, maxTokens: 4096, turnContext: "")) { reply.apply(event) }
            reply.finish(.complete)
            reply.attach(engine.takeReplay())
            return reply
        }
        let first = NeutralMessage.user("Find the mail tool")
        let reply = await run([first])
        let saved = NeutralMessage(role: .assistant, content: try JSONDecoder().decode([ContentBlock].self, from: JSONEncoder().encode(reply.blocks)))
        _ = await run([first, saved, .user("Thanks")])

        let requests = seen.requests
        try #require(requests.count == 3)
        let live = try #require(requests[1].body["messages"] as? [[String: Any]]), next = try #require(requests[2].body["messages"] as? [[String: Any]])
        #expect(types(next[1]) == ["server_tool_use", "tool_search_tool_result", "tool_use"])
        #expect(try bytes(Array(next.prefix(live.count))) == bytes(live), "What the second turn sends for the first one differs from what the first turn sent")
        #expect(try bytes(requests[2].body["tools"]) == bytes(requests[0].body["tools"]))
    }

    @Test func theNativeListIsCoreThenDeferredByNameThenLateToolsInTheOrderGiven() {
        let all = tools("system", "mail", "shell", "files", "calendar"), late = tools("mcp_b", "mail", "mcp_a")
        let bridge = ToolBridge.native(all, late: late, connect: { _ in [] }) { CapabilityCatalog(tools: $0, skills: [], servers: [:], snapshot: nil) }
        #expect(bridge.tools.map(\.name) == ["files", "shell", "find", "calendar", "mail", "system", "mcp_b", "mcp_a"], "find closes the core list")
        #expect(ToolBridge.native(all.reversed(), late: late, connect: { _ in [] }) { CapabilityCatalog(tools: $0, skills: [], servers: [:], snapshot: nil) }.tools.map(\.name) == bridge.tools.map(\.name), "The order the tools were given in does not matter")
    }
}
