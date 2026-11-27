import Foundation
import Testing
@testable import RTelegram

private let outbox = URL(fileURLWithPath: "/Users/me/.rick/run/outbox", isDirectory: true)

@Test func aStagedNameCannotLeaveItsFolder() {
    #expect(TelegramFiles.stagedName("report.pdf") == "report.pdf")
    #expect(TelegramFiles.stagedName("../../.ssh/authorized_keys") == "authorized_keys")
    #expect(TelegramFiles.stagedName("/etc/passwd") == "passwd")
    for unusable in ["", ".", "..", "/", "a/.."] {
        #expect(!["", ".", "..", "/"].contains(TelegramFiles.stagedName(unusable)), "\(unusable)")
        #expect(!TelegramFiles.stagedName(unusable).contains("/"), "\(unusable)")
    }
}

@Test func onlyPathsInsideTheOutboxAreSent() {
    #expect(TelegramFiles.isInside(outbox.path + "/A.png", folder: outbox))
    #expect(TelegramFiles.isInside(outbox.path + "/./A.png", folder: outbox))
    #expect(!TelegramFiles.isInside(outbox.path, folder: outbox))
    #expect(!TelegramFiles.isInside(outbox.path + "/../memory/me.md", folder: outbox))
    #expect(!TelegramFiles.isInside(outbox.path + "-evil/A.png", folder: outbox))
    #expect(!TelegramFiles.isInside("/Users/me/Documents/A.png", folder: outbox))
}

@Test func aStaleMessageIsHeldAndAFreshOneIsNot() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let sent = { (age: TimeInterval) in TelegramMessage(messageId: 1, date: Int(now.timeIntervalSince1970 - age), from: nil, chat: TelegramChat(id: 1)) }
    #expect(!TelegramText.isStale(sent(60), now: now))
    #expect(TelegramText.isStale(sent(TelegramText.staleAfter + 1), now: now))
}

@Test func longRepliesAreCutUnderTheLimitAndEndOnTheMac() {
    let reply = String(repeating: "word ", count: 10_000)
    let pieces = TelegramText.chunks(reply)
    #expect(pieces.count == TelegramText.maxMessages)
    #expect(pieces.allSatisfy { $0.utf16.count <= TelegramText.limit })
    #expect(pieces.last?.hasSuffix(TelegramText.overflow) == true)
    #expect(TelegramText.chunks("  ").isEmpty)
}
