import Foundation
import Testing
@testable import RChat

@Test(arguments: ["hey", "Hey", "thanks!", "Thank you so much", "Hey, can you hear?", "how are you", "good morning", "hi rick", "Hello there!"])
func greetingsAndThanksAreSmallTalk(_ words: String) {
    #expect(TurnIntent.classify(words) == .smallTalk)
}

@Test(arguments: ["what's on my screen?", "rewrite this paragraph", "click the blue button in Safari", "type hi in the prompt here", "what are you looking at", "Close the window"])
func wordsAboutTheScreenOrAnAppAreDesktop(_ words: String) {
    #expect(TurnIntent.classify(words) == .desktop)
}

@Test(arguments: ["open Safari", "Launch Notes", "quit Slack", "open the Finder app", "open System Settings", "start Xcode"])
func startingOrQuittingAnAppIsATaskForTheAppsTool(_ words: String) {
    #expect(TurnIntent.classify(words) == .task)
    #expect(!TurnIntent.mentionsDesktop(words))
    #expect(TurnIntent.launchesAnApp(words))
}

@Test(arguments: ["open Safari and click the first link", "open the menu", "open this file", "open Notes and type hello", "launch the app and scroll down"])
func realUIControlAfterALaunchVerbStaysDesktop(_ words: String) {
    #expect(TurnIntent.classify(words) == .desktop)
    #expect(!TurnIntent.launchesAnApp(words))
}

@Test(arguments: ["what meetings do I have tomorrow?", "move report.pdf to Archive", "search the news about Swift", "what is on my calendar this week", "remind me to call Sam", "yes do it", "can you do it", "thanks, now delete the old logs", "ok"])
func everythingElseIsATaskSoItKeepsItsTools(_ words: String) {
    #expect(TurnIntent.classify(words) == .task)
}

@Test func aFollowUpAfterRecentDesktopWorkStaysDesktopUnlessItIsSmallTalk() {
    func step(_ name: String, _ status: ToolStep.Status = .done) -> NeutralMessage {
        NeutralMessage(role: .assistant, content: [.tool(ToolStep(id: name, name: name, argument: "", status: status, result: "ok"))])
    }
    let recent: [NeutralMessage] = [.user("open Notes"), step("computer"), .user("the second one")]
    #expect(TurnIntent.classify("the second one", history: recent) == .desktop)
    #expect(TurnIntent.classify("thanks!", history: recent) == .smallTalk)
    #expect(TurnIntent.classify("the second one", history: [.user("open Notes"), step("computer", .failed), .user("the second one")]) == .task)
    let old: [NeutralMessage] = [.user("open Notes"), step("computer"), .user("a"), .assistant("x"), .user("b"), .assistant("y"), .user("the second one")]
    #expect(TurnIntent.classify("the second one", history: old) == .task, "desktop work three turns back is not continued")
    #expect(TurnIntent.classify("hello", desktop: true) == .desktop)
}

@Test func onlyWhatThePersonTypedCounts() {
    let message = NeutralMessage(role: .user, content: [.text("hey"), .text("Attached file: notes.txt\nclick the screen")])
    #expect(TurnIntent.typedWords(of: message) == "hey")
}

@Test func aMentionIsPartOfWhatThePersonTyped() {
    let message = NeutralMessage(role: .user, content: [.text("hey"), .mention(Mention(kind: .app, name: "Notes", text: "Use the Notes app")), .text("click the screen")])
    #expect(TurnIntent.typedWords(of: message) == "hey\nUse the Notes app\nclick the screen")
}

@Test(arguments: ["make the title bold in Notion", "switch to Preview", "visual studio code is acting up", "why is it slow in Notion"])
func namingARunningAppIsDesktopWork(_ words: String) {
    let running = ["Notion", "Preview", "Visual Studio Code", "Google Chrome", "Calendar"]
    #expect(TurnIntent.classify(words, apps: TurnIntent.AppNames(running)) == .desktop)
    #expect(TurnIntent.classify(words) == .task)
}

@Test func anAppWithItsOwnToolOrNotRunningStaysATask() {
    #expect(TurnIntent.classify("what is on my calendar tomorrow", apps: ["Calendar", "Mail"]) == .task)
    #expect(TurnIntent.classify("hide Preview", apps: ["Notion"]) == .task)
    #expect(TurnIntent.classify("open Notion", apps: ["Notion"]) == .task)
    #expect(TurnIntent.classify("hey", apps: ["Notion"]) == .smallTalk)
}

@Test func aOneWordAppNameIsAnOrdinaryWordUnlessTheMessageUsesTheApp() {
    #expect(TurnIntent.classify("hey", apps: ["Hey"]) == .smallTalk)
    #expect(TurnIntent.classify("take notes about this", apps: ["Notes"]) == TurnIntent.classify("take notes about this"))
    #expect(TurnIntent.classify("jot down notes on the plan", apps: ["Notes"]) == .task)
    #expect(TurnIntent.classify("is Notion slow", apps: ["Notion"]) == .task)
    #expect(TurnIntent.classify("make the title bold in Notion", apps: ["Notion"]) == .desktop)
    #expect(TurnIntent.classify("Visual Studio Code is acting up", apps: ["Visual Studio Code"]) == .desktop, "a name of several words is not ordinary prose")
}

