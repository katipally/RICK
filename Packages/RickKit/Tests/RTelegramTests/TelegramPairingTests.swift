import Foundation
import Testing
@testable import RTelegram

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let ana = TelegramUser(id: 5551234, username: "ana", firstName: "Ana")
private let mallory = TelegramUser(id: 666, username: "mallory", firstName: "Mal")

private func message(_ text: String?, from user: TelegramUser? = ana, chat: Int64 = 5551234, type: String = "private") -> TelegramMessage {
    TelegramMessage(messageId: 1, date: Int(start.timeIntervalSince1970), from: user, chat: TelegramChat(id: chat, type: type), text: text)
}

private func waiting(_ pairing: TelegramPairing) -> String? {
    if case .waiting(let code, _) = pairing.phase { code } else { nil }
}

private func open() -> (TelegramPairing, String) {
    var pairing = TelegramPairing()
    pairing.begin(now: start)
    return (pairing, waiting(pairing) ?? "")
}

private let paired: TelegramConfig = { var config = TelegramConfig(); config.ownerID = ana.id; config.chatID = 5551234; return config }()

@Test func aCodeIsSixDigitsAndEachBeginMakesANewOne() {
    let codes = (0..<50).map { _ in open().1 }
    #expect(codes.allSatisfy { $0.count == TelegramPairing.codeLength && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) })
    #expect(Set(codes).count > 40)
}

@Test func nothingPairsBeforeACodeIsShown() {
    var pairing = TelegramPairing()
    #expect(pairing.judge(message("123456"), config: TelegramConfig(), now: start) == .ignore)
    #expect(pairing.phase == .off)
}

@Test func theRightCodeNamesACandidateButDoesNotPair() {
    var (pairing, code) = open()
    #expect(pairing.judge(message(code), config: TelegramConfig(), now: start) == .candidate)
    #expect(pairing.phase == .confirming(ana, chat: 5551234))
    #expect(pairing.wrong == 0)
}

@Test func aStartLinkAndSpacedDigitsCarryTheCode() {
    for text in ["/start CODE", "/start@rick_bot CODE", "  CODE  ", "SPACED"] {
        var (pairing, code) = open()
        let spaced = String(code.prefix(3)) + " " + String(code.dropFirst(3))
        let sent = text.replacingOccurrences(of: "CODE", with: code).replacingOccurrences(of: "SPACED", with: spaced)
        #expect(pairing.judge(message(sent), config: TelegramConfig(), now: start) == .candidate, "\(text)")
    }
}

@Test func aWrongCodeIsIgnoredAndCounted() {
    var (pairing, code) = open()
    let wrong = code == "000000" ? "000001" : "000000"
    #expect(pairing.judge(message(wrong, from: mallory, chat: 666), config: TelegramConfig(), now: start) == .ignore)
    #expect(pairing.wrong == 1)
    #expect(waiting(pairing) == code)
}

@Test func fiveWrongCodesFromAnyoneBurnTheCode() {
    var (pairing, code) = open()
    let wrong = code == "000000" ? "000001" : "000000"
    for attempt in 0..<TelegramPairing.maxWrong {
        let sender = TelegramUser(id: Int64(100 + attempt))
        _ = pairing.judge(message(wrong, from: sender, chat: sender.id), config: TelegramConfig(), now: start)
    }
    #expect(pairing.phase == .ended(.tooManyWrong))
    #expect(pairing.judge(message(code), config: TelegramConfig(), now: start) == .ignore)
    #expect(pairing.phase == .ended(.tooManyWrong))
}

@Test func aMessageFullOfGuessesIsOneWrongTry() {
    var (pairing, code) = open()
    let guesses = (0..<1000).map { String(format: "%06d", $0) }.filter { $0 != code }.joined(separator: " ")
    #expect(pairing.judge(message(guesses, from: mallory, chat: 666), config: TelegramConfig(), now: start) == .ignore)
    #expect(pairing.wrong == 1)
}

@Test func aBareStartOrAPhotoCostsNoTry() {
    var (pairing, _) = open()
    _ = pairing.judge(message("/start"), config: TelegramConfig(), now: start)
    _ = pairing.judge(message(nil), config: TelegramConfig(), now: start)
    #expect(pairing.wrong == 0)
}

@Test func anExpiredCodeNoLongerPairs() {
    var (pairing, code) = open()
    let late = start.addingTimeInterval(TelegramPairing.window)
    #expect(pairing.judge(message(code), config: TelegramConfig(), now: late) == .ignore)
    #expect(pairing.phase == .ended(.expired))
}

@Test func expiringEarlyOrAfterANewCodeLeavesTheLiveCodeAlone() {
    var (pairing, code) = open()
    pairing.expire(now: start.addingTimeInterval(TelegramPairing.window - 1))
    #expect(waiting(pairing) == code)
    pairing.begin(now: start.addingTimeInterval(60))
    pairing.expire(now: start.addingTimeInterval(TelegramPairing.window))
    #expect(waiting(pairing) != nil)
}

@Test func aCodeIsUsedOnce() {
    var (pairing, code) = open()
    _ = pairing.judge(message(code), config: TelegramConfig(), now: start)
    #expect(pairing.judge(message(code, from: mallory, chat: 666), config: TelegramConfig(), now: start) == .ignore)
    #expect(pairing.phase == .confirming(ana, chat: 5551234))
    pairing.decline()
    #expect(pairing.phase == .ended(.declined))
    #expect(pairing.judge(message(code), config: TelegramConfig(), now: start) == .ignore)
}

@Test func groupChatsAndSenderlessMessagesNeverPair() {
    var (pairing, code) = open()
    #expect(pairing.judge(message(code, chat: -100, type: "group"), config: TelegramConfig(), now: start) == .ignore)
    #expect(pairing.judge(message(code, from: nil), config: TelegramConfig(), now: start) == .ignore)
    #expect(pairing.wrong == 0)
    #expect(waiting(pairing) == code)
}

@Test func oncePairedOnlyTheOwnerInTheOwnersChatIsHeard() {
    var pairing = TelegramPairing()
    #expect(pairing.judge(message("hi"), config: paired, now: start) == .owner)
    #expect(pairing.judge(message("hi", from: mallory, chat: 666), config: paired, now: start) == .ignore)
    #expect(pairing.judge(message("hi", from: ana, chat: 999), config: paired, now: start) == .ignore)
    #expect(pairing.judge(message("hi", from: mallory, chat: 5551234), config: paired, now: start) == .ignore)
}

@Test func oncePairedACodeFromAnotherChatDoesNothing() {
    var (pairing, code) = open()
    #expect(pairing.judge(message(code, from: mallory, chat: 666), config: paired, now: start) == .ignore)
    #expect(pairing.wrong == 0)
}

@Test func afterUnpairTheOldOwnerIsIgnoredUntilANewCodeIsConfirmed() {
    var unpaired = paired
    (unpaired.ownerID, unpaired.chatID) = (nil, nil)
    var pairing = TelegramPairing()
    #expect(pairing.judge(message("hi"), config: unpaired, now: start) == .ignore)
    pairing.begin(now: start)
    #expect(pairing.judge(message("hi"), config: unpaired, now: start) == .ignore)
    #expect(pairing.judge(message(waiting(pairing) ?? ""), config: unpaired, now: start) == .candidate)
}

@Test func buttonsCountOnlyFromTheOwnerInTheOwnersChat() {
    let own = TelegramCallback(id: "1", from: ana, message: message(nil), data: "a:1")
    let stranger = TelegramCallback(id: "2", from: mallory, message: message(nil), data: "a:1")
    let elsewhere = TelegramCallback(id: "3", from: ana, message: message(nil, chat: 999), data: "a:1")
    #expect(TelegramPairing.owns(own, config: paired))
    #expect(!TelegramPairing.owns(stranger, config: paired))
    #expect(!TelegramPairing.owns(elsewhere, config: paired))
    #expect(!TelegramPairing.owns(own, config: TelegramConfig()))
}

@Test func theKeeperGateMatchesSenderAndChat() {
    #expect(TelegramUpdate(updateId: 1, message: message("hi")).isFrom(owner: ana.id, chat: 5551234))
    #expect(!TelegramUpdate(updateId: 1, message: message("hi", from: mallory, chat: 5551234)).isFrom(owner: ana.id, chat: 5551234))
    #expect(!TelegramUpdate(updateId: 1, message: message("hi", chat: 999)).isFrom(owner: ana.id, chat: 5551234))
    #expect(!TelegramUpdate(updateId: 1, message: message("hi", from: nil)).isFrom(owner: ana.id, chat: 5551234))
    let press = TelegramCallback(id: "1", from: ana, message: message(nil), data: "a:1")
    #expect(TelegramUpdate(updateId: 1, callbackQuery: press).isFrom(owner: ana.id, chat: 5551234))
    #expect(!TelegramUpdate(updateId: 1, callbackQuery: TelegramCallback(id: "1", from: ana, message: nil, data: "a:1")).isFrom(owner: ana.id, chat: 5551234))
    #expect(!TelegramUpdate(updateId: 1).isFrom(owner: ana.id, chat: 5551234))
}

@Test func displayNamesLoseDirectionAndControlCharacters() {
    #expect(TelegramUser(id: 1, firstName: "Ana", lastName: "Lima").displayName == "Ana Lima")
    #expect(TelegramUser(id: 1, firstName: "Ana\u{202E}nimda", lastName: "\u{200B}x\n").displayName == "Ananimda x")
    #expect(TelegramUser(id: 1).displayName.isEmpty)
}

@Test func theLastNameDecodesFromTheBotAPI() throws {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let user = try decoder.decode(TelegramUser.self, from: Data(#"{"id":7,"first_name":"Ana","last_name":"Lima","username":"ana"}"#.utf8))
    #expect(user == TelegramUser(id: 7, username: "ana", firstName: "Ana", lastName: "Lima"))
}

@Test func anAccountWaitingToBeConfirmedExpiresAndCanBeDeclined() {
    var (pairing, code) = open()
    let sent = start.addingTimeInterval(TelegramPairing.window - 30)
    #expect(pairing.judge(message(code), config: TelegramConfig(), now: sent) == .candidate)
    #expect(pairing.deadline == sent.addingTimeInterval(TelegramPairing.window), "the person gets a full window to confirm")
    pairing.expire(now: sent.addingTimeInterval(TelegramPairing.window - 1))
    #expect(pairing.phase == .confirming(ana, chat: 5551234))
    pairing.expire(now: sent.addingTimeInterval(TelegramPairing.window))
    #expect(pairing.phase == .ended(.expired) && pairing.deadline == nil, "a stale candidate card no longer waits for a click")
    var (declined, again) = open()
    _ = declined.judge(message(again), config: TelegramConfig(), now: start)
    declined.decline()
    #expect(declined.phase == .ended(.declined) && declined.deadline == nil)
}

@Test func theOwnerNameIsCleanedLikeEveryOtherDisplayName() {
    let spoof = TelegramUser(id: 1, firstName: "Ana\u{202E}nimda", lastName: "\u{200B}Admin")
    #expect(spoof.displayName == "Ananimda Admin")
}
