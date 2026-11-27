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
