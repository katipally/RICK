import Foundation
import RCore
import Testing
@testable import RChat

private let installed = TurnIntent.AppNames([], installed: ["Safari", "Notes", "Slack", "System Settings", "Xcode"])

@Test(arguments: ["what's on my screen?", "rewrite this paragraph", "click the blue button in Safari", "type hi in the prompt here", "what are you looking at", "Close the window"])
func wordsAboutTheScreenOrAnAppAreDesktop(_ words: String) {
    #expect(TurnIntent.classify(words) == .desktop)
}

@Test(arguments: ["open Safari", "Launch Notes", "quit Slack", "open the Finder app", "open System Settings", "start Xcode"])
func startingOrQuittingAnAppIsATaskForTheAppsTool(_ words: String) {
    #expect(TurnIntent.classify(words, apps: installed) == .task)
    #expect(!TurnIntent.Words(words).mentionsDesktop)
    #expect(TurnIntent.launchesAnApp(TurnIntent.Words(words), apps: installed))
}

@Test(arguments: ["start a timer", "open my calendar", "quit smoking", "start the meeting notes", "launch a new project plan", "open Notes and type hello"])
func aLaunchVerbBeforeSomethingThatIsNotAnAppGetsNoAppNote(_ words: String) {
    #expect(!TurnIntent.launchesAnApp(TurnIntent.Words(words), apps: installed))
}

@Test(arguments: ["open Safari and click the first link", "open the menu", "open this file", "open Notes and type hello", "launch the app and scroll down"])
func realUIControlAfterALaunchVerbStaysDesktop(_ words: String) {
    #expect(TurnIntent.classify(words, apps: installed) == .desktop)
    #expect(!TurnIntent.launchesAnApp(TurnIntent.Words(words), apps: installed))
}

@Test(arguments: ["what meetings do I have tomorrow?", "move report.pdf to Archive", "search the news about Swift", "what is on my calendar this week", "remind me to call Sam", "yes do it", "can you do it", "thanks, now delete the old logs", "ok", "hey", "thanks!"])
func everythingElseIsATask(_ words: String) {
    #expect(TurnIntent.classify(words) == .task)
}

@Test func aFollowUpAfterRecentDesktopWorkStaysDesktop() {
    func step(_ name: String, _ status: ToolStep.Status = .done) -> NeutralMessage {
        NeutralMessage(role: .assistant, content: [.tool(ToolStep(id: name, name: name, argument: "", status: status, result: "ok"))])
    }
    let recent: [NeutralMessage] = [.user("open Notes"), step("click"), .user("the second one")]
    #expect(TurnIntent.classify("the second one", history: recent) == .desktop)
    #expect(TurnIntent.classify("the second one", history: [.user("open Notes"), step("click", .failed), .user("the second one")]) == .task)
    let old: [NeutralMessage] = [.user("open Notes"), step("click"), .user("a"), .assistant("x"), .user("b"), .assistant("y"), .user("the second one")]
    #expect(TurnIntent.classify("the second one", history: old) == .task, "desktop work three turns back is not continued")
    #expect(TurnIntent.classify("hello", desktop: true) == .desktop)
}

@Test func onlyWhatThePersonTypedCounts() {
    let message = NeutralMessage(role: .user, content: [.text("hey"), .text("Attached file: notes.txt\nclick the screen")])
    #expect(message.content.typedWords == "hey")
}

@Test func aMentionIsPartOfWhatThePersonTyped() {
    let message = NeutralMessage(role: .user, content: [.text("hey"), .mention(Mention(kind: .app, name: "Notes", text: "Use the Notes app")), .text("click the screen")])
    #expect(message.content.typedWords == "hey\nUse the Notes app\nclick the screen")
}

@Test func aQuoteOrDashAtTheEdgeOfAWordIsNotPartOfIt() {
    #expect(TurnIntent.Words("'open' -menu \u{2019}click\u{2019} don't follow-up").tokens == ["open", "menu", "click", "don't", "follow-up"])
    #expect(TurnIntent.Words("\"click\" the 'button'").mentionsDesktop)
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
    #expect(TurnIntent.classify("hey", apps: ["Notion"]) == .task)
}

@Test func aOneWordAppNameIsAnOrdinaryWordUnlessTheMessageUsesTheApp() {
    #expect(TurnIntent.classify("hey", apps: ["Hey"]) == .task)
    #expect(TurnIntent.classify("take notes about this", apps: ["Notes"]) == TurnIntent.classify("take notes about this"))
    #expect(TurnIntent.classify("jot down notes on the plan", apps: ["Notes"]) == .task)
    #expect(TurnIntent.classify("is Notion slow", apps: ["Notion"]) == .task)
    #expect(TurnIntent.classify("make the title bold in Notion", apps: ["Notion"]) == .desktop)
    #expect(TurnIntent.classify("Visual Studio Code is acting up", apps: ["Visual Studio Code"]) == .desktop, "a name of several words is not ordinary prose")
}


@Test func aGreetingOrPlainQuestionNeedsNoScreenButAPointingOrDesktopMessageMay() {
    for plain in ["hi", "hey Rick", "what time is it", "remind me to call mum at 5"] { #expect(!TurnIntent.mayNeedScreen(.init(plain)), "\(plain)") }
    for shown in ["what is this", "summarize what's here", "click the button", "what's on my screen"] { #expect(TurnIntent.mayNeedScreen(.init(shown)), "\(shown)") }
    #expect(TurnIntent.mayNeedScreen(.init("hi"), desktop: true))
    for shown in ["what's that error", "why did those buttons move", "who wrote that message"] { #expect(TurnIntent.mayNeedScreen(.init(shown)), "\(shown)") }
    for plain in ["what's 15% of 80", "I think that is fine", "tell me about that"] { #expect(!TurnIntent.mayNeedScreen(.init(plain)), "\(plain)") }
}

@Test func aTourOfTheScreenIsAskedForInSeveralWays() {
    for asked in ["Explain my screen", "can you explain this window", "What am I looking at?", "what's on my screen right now", "Walk me through this screen please", "what’s on my screen"] { #expect(TurnIntent.explainsScreen(.init(asked)), "\(asked)") }
    for plain in ["what is this", "explain recursion", "what's on my calendar", "open the screen settings", "hi"] { #expect(!TurnIntent.explainsScreen(.init(plain)), "\(plain)") }
}

@Test func namingARunningAppMayNeedTheScreenButOnlyWhileItRuns() {
    let notion = TurnIntent.AppNames(["Notion"])
    #expect(TurnIntent.mayNeedScreen(.init("bold the title in Notion"), apps: notion))
    #expect(!TurnIntent.mayNeedScreen(.init("bold the title in Notion")))
    #expect(!TurnIntent.mayNeedScreen(.init("hi"), apps: notion))
}
