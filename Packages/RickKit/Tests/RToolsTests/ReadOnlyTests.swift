import Foundation
import FoundationModels
import Testing
@testable import RChat
import RComputer
import RHome
import RSandbox
@testable import RTools

/// A read-only turn lists every tool, so the list does not change with the message; the gate is what keeps a change from running.
/// Each case calls a change through the turn's own tool set with an approver that would allow anything, so only the read-only gate can stop it.
@MainActor
struct ReadOnlyTests {
    private static let refused = "nothing was changed"

    private func readOnlyTools(_ h: Harness, memory: MemoryStore) -> [String: any Tool] {
        var system = h.system
        system.memory = memory
        system.sandbox = SandboxManager(directory: h.root.appending(path: "sandbox")) { SandboxConfig() }
        return Dictionary(uniqueKeysWithValues: RickTools.make(system, approver: h.approver, trace: h.trace, readOnly: true, userWords: "draft only").map { ($0.name, $0) })
    }

    @Test func aReadOnlyTurnListsTheSameToolsAsAnyOtherAndRefusesEveryChangeWhenCalled() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let store = MemoryStore(directory: h.root.appending(path: "memory"))
        try await store.remember("The user's cat is named Pixel.", source: "my cat is Pixel")
        var system = h.system
        system.memory = store
        system.sandbox = SandboxManager(directory: h.root.appending(path: "sandbox")) { SandboxConfig() }
        let normal = RickTools.make(system, approver: h.approver, trace: h.trace).map { [$0.name, $0.description].joined(separator: "|") }
        let quiet = RickTools.make(system, approver: h.approver, trace: h.trace, readOnly: true).map { [$0.name, $0.description].joined(separator: "|") }
        #expect(quiet == normal && quiet.count > 10)

        let tools = readOnlyTools(h, memory: store)
        try "keep".write(to: h.home.appending(path: "a.txt"), atomically: true, encoding: .utf8)
        h.workspace.apps = [AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 77)]
        let files = try #require(tools["files"] as? FilesTool), shell = try #require(tools["shell"] as? ShellTool), mail = try #require(tools["mail"] as? MailTool)
        let messages = try #require(tools["messages"] as? MessagesTool), memory = try #require(tools["memory"] as? MemoryTool), clipboard = try #require(tools["clipboard"] as? ClipboardTool)
        let apps = try #require(tools["apps"] as? AppsTool), notify = try #require(tools["notify"] as? NotifyTool), sandbox = try #require(tools["sandbox"] as? SandboxTool)
        var replies: [String: String] = [:]
        replies["files write"] = try await files.call(arguments: .init(action: .write, path: "new.txt", text: "x"))
        replies["files move"] = try await files.call(arguments: .init(action: .move, path: "a.txt", dest: "b.txt"))
        replies["files trash"] = try await files.call(arguments: .init(action: .trash, path: "a.txt"))
        replies["shell write"] = try await shell.call(arguments: .init(command: "touch made.txt"))
        replies["shell read"] = try await shell.call(arguments: .init(command: "ls"))
        replies["mail send"] = try await mail.call(arguments: .init(action: .send, to: "ana@example.com", subject: "Hi", body: "Hello"))
        replies["messages send"] = try await messages.call(arguments: .init(to: "+15551234567", text: "Hi"))
        replies["memory save"] = try await memory.call(arguments: .init(action: .save, text: "Likes tea."))
        replies["memory delete"] = try await memory.call(arguments: .init(action: .delete, text: "Pixel"))
        replies["clipboard write"] = try await clipboard.call(arguments: .init(action: .write, text: "copied"))
        replies["apps open"] = try await apps.call(arguments: .init(action: .open, target: "Notes"))
        replies["apps quit"] = try await apps.call(arguments: .init(action: .quit, target: "Notes"))
        replies["apps openURL"] = try await apps.call(arguments: .init(action: .openURL, target: "https://example.com"))
        replies["notify"] = try await notify.call(arguments: .init(title: "Hello", body: nil))
        replies["sandbox start"] = try await sandbox.call(arguments: .init(action: .start))
        replies["sandbox exec"] = try await sandbox.call(arguments: .init(action: .exec, command: "touch x"))
        replies["sandbox stop"] = try await sandbox.call(arguments: .init(action: .stop))
        for (call, reply) in replies { #expect(reply.contains(Self.refused), "\(call): \(reply)") }

        #expect(h.presenter.asked.isEmpty, "no card was shown, so nothing waited on an approval that a stray allow could give")
        #expect(h.process.specs.isEmpty && h.workspace.launched.isEmpty && h.workspace.terminated.isEmpty && h.workspace.opened.isEmpty && h.workspace.trashed.isEmpty)
        #expect(h.pasteboard.read() == nil && h.notifier.titles.isEmpty)
        #expect(try String(contentsOf: h.home.appending(path: "a.txt"), encoding: .utf8) == "keep")
        #expect(!FileManager.default.fileExists(atPath: h.home.appending(path: "new.txt").path) && !FileManager.default.fileExists(atPath: h.home.appending(path: "b.txt").path))
        #expect(await store.facts().map(\.text) == ["The user's cat is named Pixel."])
    }

    @Test func aReadOnlyTurnStillReadsWithoutAsking() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let store = MemoryStore(directory: h.root.appending(path: "memory"))
        try await store.remember("The user's cat is named Pixel.", source: "my cat is Pixel")
        let tools = readOnlyTools(h, memory: store)
        try "hello there".write(to: h.home.appending(path: "a.txt"), atomically: true, encoding: .utf8)
        h.pasteboard.write("on the clipboard")
        let files = try #require(tools["files"] as? FilesTool), clipboard = try #require(tools["clipboard"] as? ClipboardTool), memory = try #require(tools["memory"] as? MemoryTool)
        #expect(try await files.call(arguments: .init(action: .read, path: "a.txt")).contains("hello there"))
        #expect(try await clipboard.call(arguments: .init(action: .read)).contains("on the clipboard"))
        #expect(try await memory.call(arguments: .init(action: .search, text: "cat")).contains("Pixel"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func aReadOnlyTurnRefusesTheBoardWithoutAsking() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let computer = ComputerTurn(backend: .apple, approver: h.approver, trace: h.trace, instructions: "", maxTokens: 512, readOnly: true, stop: {})
        defer { computer.finish() }
        let board = try #require(RickTools.board(computer: computer, approver: h.approver, trace: h.trace, readOnly: true).first as? BoardTool)
        let reply = try await board.call(arguments: BoardArguments(items: nil, clear: ["all"]))
        #expect(reply.contains(Self.refused) && h.presenter.asked.isEmpty)
    }

    @Test func aReadOnlyTurnListsTheSameComputerToolsAsAnyOtherTurn() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func listing(readOnly: Bool) throws -> [String] {
            let computer = ComputerTurn(backend: .apple, approver: h.approver, trace: h.trace, instructions: "", maxTokens: 512, readOnly: readOnly, stop: {})
            defer { computer.finish() }
            return try computer.tools.map { [$0.name, $0.description, String(decoding: try encoder.encode($0.parameters), as: UTF8.self)].joined(separator: "|") }
        }
        let quiet = try listing(readOnly: true)
        #expect(quiet == (try listing(readOnly: false)) && quiet.count == 3)
    }
}
