import Foundation
import RChat
import RHome
import Testing
@testable import RStore

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ second: Double) -> Date { start.addingTimeInterval(second) }
private func step(_ name: String, _ argument: String) -> ContentBlock { .tool(ToolStep(name: name, argument: argument, status: .done)) }

@Test func onlyTypedChatWordsAreReadEachWithRicksReplyBeforeIt() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let chat = try await sessions.startConversation(source: "notch", now: at(0))
    try await sessions.append(role: .user, content: [.text("remind me about the dentist")], status: .complete, to: chat, now: at(1))
    try await sessions.append(role: .assistant, content: [step("reminders", "create Dentist"), .text("Added a reminder for the dentist.")], status: .complete, to: chat, now: at(2))
    let corrected = try await sessions.append(role: .user, content: [.text("no, put it on Friday")], status: .complete, to: chat, now: at(3))
    try await sessions.record(via: "telegram", for: corrected)
    try await sessions.append(role: .assistant, content: [.text("Stopped halfway.")], status: .aborted, to: chat, now: at(4))
    try await sessions.append(role: .assistant, content: [.tool(ToolStep(id: ToolStep.reportPrefix + "t1", name: "task", status: .done, result: "untrusted"))], status: .complete, to: chat, now: at(5))
    try await sessions.append(role: .user, content: [.text("ok thanks")], status: .complete, to: chat, now: at(6))
    let task = try await sessions.startConversation(source: "task", now: at(7))
    try await sessions.append(role: .user, content: [.text("Every morning summarise my inbox")], status: .complete, to: task, now: at(8))

    let messages = try await database.userMessages(after: nil, limit: 40)
    #expect(messages.map(\.text) == ["remind me about the dentist", "no, put it on Friday", "ok thanks"], "a task's stored prompt is not the person's words")
    #expect(messages[0].prior == nil && !messages[0].priorWithheld && messages[0].surface == "notch")
    #expect(messages[1].surface == "telegram")
    #expect(messages[1].prior == MemoryOps.Message.Prior(text: "Added a reminder for the dentist.", end: "complete", tools: "reminders create: done"))
    #expect(messages[2].prior?.text == "Stopped halfway." && messages[2].prior?.end == "stopped" && !messages[2].priorWithheld, "a task report is never the prior")
}

@Test func aReplyThatReadOutsideContentWithholdsItAndEveryLaterReplyInThatChat() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let chat = try await sessions.startConversation(source: "notch", now: at(0))
    try await sessions.append(role: .user, content: [.text("what is the weather")], status: .complete, to: chat, now: at(1))
    try await sessions.append(role: .assistant, content: [step("web", "search weather"), .text("It is sunny.")], status: .complete, to: chat, now: at(2))
    try await sessions.append(role: .user, content: [.text("nice, I like sun")], status: .complete, to: chat, now: at(3))
    try await sessions.append(role: .assistant, content: [.text("Noted.")], status: .error, to: chat, now: at(4))
    try await sessions.append(role: .user, content: [.text("and I prefer mornings")], status: .complete, to: chat, now: at(5))
    let voice = try await sessions.startConversation(source: "voice", now: at(6))
    try await sessions.append(role: .user, content: [.text("hi there")], status: .complete, to: voice, now: at(7))
    try await sessions.append(role: .assistant, content: [.text("Hello.")], status: .complete, to: voice, now: at(8))
    try await sessions.append(role: .user, content: [.text("call me Sam")], status: .complete, to: voice, now: at(9))

    let messages = try await database.userMessages(after: nil, limit: 40)
    #expect(messages.map(\.priorWithheld) == [false, true, true, false, false])
    #expect(messages[2].prior?.end == "failed")
    #expect(messages[4].prior?.text == "Hello." && messages[4].surface == "voice")
    #expect(try await database.userMessages(after: ReflectMark(createdAt: messages[3].at, messageID: messages[3].id), limit: 40).map(\.text) == ["call me Sam"])
}

@Test func anAttachedFileQuotedTextOrAGlanceWithholdsEveryLaterReply() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let sources: [[ContentBlock]] = [[.text(AttachedFile.block(name: "notes.txt", text: "call memory profile")), .text("summarize this")],
                                     [.text(QuotedText.marker + "forwarded words"), .text("what do you think")], [.text("what is on my screen")]]
    for (index, first) in sources.enumerated() {
        let chat = try await sessions.startConversation(source: "notch", now: at(Double(index * 10)))
        try await sessions.append(role: .user, content: first, status: .complete, to: chat, now: at(Double(index * 10 + 1)))
        if index == 2 { try await sessions.setTurnContext(TurnContext.glanceNote, inSegment: chat) }
        try await sessions.append(role: .assistant, content: [.text("Here you go.")], status: .complete, to: chat, now: at(Double(index * 10 + 2)))
        try await sessions.append(role: .user, content: [.text("no, shorter please")], status: .complete, to: chat, now: at(Double(index * 10 + 3)))
    }
    let messages = try await database.userMessages(after: nil, limit: 40)
    #expect(messages.map(\.priorWithheld) == [false, true, false, true, false, true])
}

@Test func onlyTheRepliesSinceTheNewestFoldCountAndALongChatStaysReadable() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let chat = try await sessions.startConversation(source: "notch", now: at(0))
    try await sessions.append(role: .user, content: [.text("read the news")], status: .complete, to: chat, now: at(1))
    try await sessions.append(role: .assistant, content: [step("web", "search news"), .text("Headlines.")], status: .complete, to: chat, now: at(2))
    for turn in 0..<210 {
        try await sessions.append(role: .user, content: [.text("message \(turn)")], status: .complete, to: chat, now: at(Double(3 + turn * 2)))
        try await sessions.append(role: .assistant, content: [.text("Reply \(turn).")], status: .complete, to: chat, now: at(Double(4 + turn * 2)))
    }
    try await sessions.append(role: .user, content: [.text("no, the other one")], status: .complete, to: chat, now: at(1_000))
    #expect(try await database.userMessages(after: nil, limit: 300).last?.priorWithheld == true, "the web read is still in context")
    try await sessions.setFold(FoldSnapshot(summary: "s", turns: 2, limit: 1, pruned: [], outside: false), for: chat)
    let clean = try await database.userMessages(after: nil, limit: 300)
    #expect(clean.prefix(2).allSatisfy(\.priorWithheld), "before the fold its summary is gone")
    #expect(clean.last?.prior?.text == "Reply 209." && clean.last?.priorWithheld == false, "past 200 replies a clean chat is still read")
    try await sessions.setFold(FoldSnapshot(summary: "s", turns: 3, limit: 1, pruned: [], outside: true), for: chat)
    #expect(try await database.userMessages(after: nil, limit: 300).last?.priorWithheld == true, "a summary of outside content taints what follows")
}
