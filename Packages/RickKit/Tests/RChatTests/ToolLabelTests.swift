import Testing
@testable import RChat

struct ToolLabelTests {
    @Test func everyToolRickRegistersHasAFriendlyLabel() {
        let titles: [String: String] = [
            "shell": "Running a command", "files": "Working with files", "desktop_worker": "Delegating", "read_skill": "Reading a skill", "mcp_github_search": "Calling a tool",
            "calendar": "Checking your calendar", "mail": "Working with mail", "update_plan": "Planning", "board": "Showing a card", "something_new": "Working", "generate_image": "Making a picture",
            "memory": "Recalling", "browse": "Using Chrome", "schedule": "Scheduling", "task": "Working with a task", "card": "Making a card", "system": "Changing a Mac setting",
        ]
        for (name, title) in titles { #expect(ToolLabel.title(name: name, argument: "") == title, "\(name)") }
    }

    @Test func aDriverToolShowsTheLineItReportsAndAnEmptyOneItsOwnWords() {
        for name in DriverToolNames.all {
            let title = ToolLabel.title(name: name, argument: "")
            #expect(!title.isEmpty && title != "Working", "\(name)")
        }
    }

    @Test func anAppCommandNamesTheAppAndNeverItsArguments() {
        #expect(ToolLabel.title(name: "app", argument: "run Notes create-note") == "Running a Notes command")
        #expect(ToolLabel.title(name: "app", argument: "run Visual Studio Code open-file") == "Running a Visual Studio Code command")
        #expect(ToolLabel.title(name: "app", argument: "help Notes") == "Using Notes")
        #expect(ToolLabel.title(name: "app", argument: "list") == "Checking your apps")
        #expect(ToolLabel.title(name: "app", argument: "discover presentation slides") == "Finding apps")
        #expect(ToolLabel.title(name: "app", argument: "run") == "Using an app")
        #expect(ToolLabel.title(name: "app", argument: "run com.apple.Notes create", appName: { $0 == "com.apple.Notes" ? "Notes" : $0 }) == "Running a Notes command")
    }

    @Test func theActionPicksTheTitleAndOnlyNonPrivateToolsShowADetail() {
        #expect(ToolLabel.title(name: "files", argument: "read notes.txt") == "Reading a file: notes.txt")
        #expect(ToolLabel.title(name: "calendar", argument: "create Dentist tomorrow") == "Adding an event: Dentist tomorrow")
        #expect(ToolLabel.title(name: "mail", argument: "send boss@example.com Salary") == "Sending mail", "mail never shows its arguments")
        #expect(ToolLabel.title(name: "clipboard", argument: "write hunter2") == "Using the clipboard")
        #expect(ToolLabel.title(name: "web", argument: "fetch https://example.com") == "Reading a page: https://example.com")
    }

    @Test func aLongDetailIsCutToTheLimitWithAnEllipsis() {
        let title = ToolLabel.title(name: "files", argument: "read " + String(repeating: "a", count: 100))
        #expect(title == "Reading a file: " + String(repeating: "a", count: ToolLabel.maxDetailLength - 1) + "…")
    }
}
