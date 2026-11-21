import Testing
@testable import RChat

private let outsideTheUI: Set<String> = ["shell", "files", "automation", "app"]

@Test(arguments: [
    ("Don't use the terminal", ["shell"]),
    ("do not use the shell for this", ["shell"]),
    ("no shell please", ["shell"]),
    ("Never run any shell commands", ["shell"]),
    ("without the command line", ["shell", "app"]),
    ("skip the CLI", ["shell", "app"]),
    ("Do not use the files tool", ["files"]),
    ("don't use the file system", ["files"]),
    ("not the shell or files", ["shell", "files"]),
    ("Create the note, not the shell or file tools. Do not sign in to anything.", ["shell", "files"]),
    ("avoid AppleScript", ["automation"]),
    ("use the UI instead of the shell", ["shell"]),
    ("you can\u{2019}t use the terminal", ["shell"]),
] as [(String, [String])])
func aNegatedToolIsRuledOut(_ words: String, _ tools: [String]) {
    #expect(ToolRestriction(words).tools == Set(tools))
}

@Test(arguments: [
    "Use the apps' UI for everything, not the shell or file tools. Do not sign in to anything.",
    "UI only",
    "Do it through the GUI only",
    "only use the app's interface",
    "use the UI for everything",
    "Use only the apps UI",
    "solely via the UI",
])
func askingForTheUIAloneRulesOutEveryRouteAroundIt(_ words: String) {
    #expect(ToolRestriction(words).tools.isSuperset(of: outsideTheUI))
    #expect(ToolRestriction(words).tools.subtracting(outsideTheUI).isEmpty)
}

@Test(arguments: [
    "use the shell to make the folder",
    "run mkdir in the terminal",
    "Use the shell to create the folder, then do the rest in the UI",
    "save my files to the Desktop",
    "don't delete my files",
    "don't use my files for training",
    "do not sign in to anything",
    "don't forget to use the shell",
    "open the terminal",
    "use the shell, not the UI",
    "fix the UI",
    "show me the interface for settings",
    "what files are on my desktop",
    "the only shell script I have is deploy.sh",
    "",
])
func noRestrictionWhenTheUserDidNotAskForOne(_ words: String) {
    let restriction = ToolRestriction(words)
    #expect(restriction.isEmpty)
    #expect(restriction.note.isEmpty)
    #expect(restriction.allows("shell") && restriction.allows("files"))
}

@Test func aRestrictionNamesWhatIsClosedAndLeavesTheRestOpen() {
    let restriction = ToolRestriction("don't use the shell")
    #expect(!restriction.allows("shell"))
    #expect(restriction.allows("files") && restriction.allows("calendar") && restriction.allows("click"))
    #expect(restriction.note.contains("shell") && !restriction.note.contains("files") && !restriction.note.contains("driver"))
}
