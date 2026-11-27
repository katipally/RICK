import Foundation
import Testing
@testable import RApps
@testable import RComputer

struct AppPlaybooksTests {
    private func book(_ app: String, _ bundle: String, _ words: String, body: String = "Routes: one.\nGoals: two.") -> String {
        "---\napp: \(app)\nbundle: \(bundle)\nwords: \(words)\n---\n\(body)\n"
    }
    private var books: AppPlaybooks {
        AppPlaybooks(files: [book("Mail", "com.apple.mail", "mail, email, inbox"), book("Notes", "com.apple.Notes", "notes"), book("System Settings", "com.apple.systempreferences", "settings, wifi")])
    }

    @Test func frontAppMatchesByNameOrBundleID() {
        #expect(books.matching(goal: "do it", front: "mail").map(\.app) == ["Mail"])
        #expect(books.matching(goal: "do it", front: "com.apple.Notes").map(\.app) == ["Notes"])
        #expect(books.matching(goal: "do it", front: "System Settings").map(\.app) == ["System Settings"])
    }

    @Test func goalWordsMatchAppsAndNoneMatchesNothing() {
        #expect(books.matching(goal: "Check my email inbox", front: "").map(\.app) == ["Mail"])
        #expect(books.matching(goal: "turn wifi off", front: "Safari").map(\.app) == ["System Settings"])
        #expect(books.matching(goal: "what is the weather", front: "Safari").isEmpty)
        #expect(books.note(goal: "what is the weather", front: "", characters: 5_000) == "")
    }

    @Test func frontComesFirstThenMostWordsAndAtMostTwoShown() {
        let many = AppPlaybooks(files: (0..<20).map { book("App\($0)", "x.app\($0)", "shared, only\($0)") } + [book("Front", "x.front", "front")])
        #expect(many.matching(goal: "shared only3 only4", front: "front").map(\.app) == ["Front", "App3"])
        #expect(many.matching(goal: "shared", front: "").count == AppPlaybooks.maxShown)
        #expect(many.matching(goal: "shared only3 only4", front: "").map(\.app) == ["App3", "App4"])
    }

    @Test func aUserSkillNamedForTheAppReplacesItsPlaybook() {
        let covered = AppPlaybooks.covered(by: ["mail-triage", "unrelated"])
        #expect(books.matching(goal: "email", front: "Mail", covered: covered).isEmpty)
        #expect(books.matching(goal: "settings", front: "", covered: AppPlaybooks.covered(by: ["system-health"])).map(\.app) == ["System Settings"])
    }

    @Test func noteStaysWithinTheCharactersAndCutsAtALineEnd() {
        let long = AppPlaybooks(files: [book("Mail", "com.apple.mail", "mail", body: (1...200).map { "Line number \($0) of the playbook." }.joined(separator: "\n"))])
        for characters in [0, 100, AppPlaybooks.header.count + 300, 700, 1_400, 2_400] {
            let note = long.note(goal: "mail", front: "", characters: characters)
            #expect(note.count <= max(characters, 0))
            #expect(note.isEmpty || note.hasSuffix("playbook."))
        }
        #expect(long.note(goal: "mail", front: "", characters: 2_400).hasPrefix(AppPlaybooks.header))
        #expect(AppPlaybooks.header.contains("is loaded with find") && AppPlaybooks.header.contains("automation_not_granted"))
        #expect(AppPlaybooks.header.contains("otherwise drive the app with the driver tools") && !AppPlaybooks.header.contains("first route that fits"))
    }

    @Test func aMalformedFileIsSkipped() {
        let bad = AppPlaybooks(files: ["no front matter", "---\napp: X\n---\nbody", "---\napp: X\nbundle: b\nwords: w\n---\n", book("Mail", "com.apple.mail", "mail")])
        #expect(bad.all.map(\.app) == ["Mail"])
    }

    @Test func everyBundledPlaybookParsesFitsAndHasNoEmDash() throws {
        let folder = try #require(Bundle.module.resourceURL?.appendingPathComponent("Playbooks"))
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "md" }
        #expect(files.count == AppPlaybooks.bundled.all.count && !files.isEmpty)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let parsed = try #require(AppPlaybook.parse(source), "\(file.lastPathComponent)")
            #expect(file.lastPathComponent == parsed.bundleID + ".md")
            #expect(parsed.text.split { $0.isWhitespace }.count <= 350, "\(file.lastPathComponent)")
            #expect(!source.contains("\u{2014}") && !source.contains("\u{2013}"), "\(file.lastPathComponent)")
            #expect(parsed.text.contains("driver tools"), "\(file.lastPathComponent)")
        }
    }

    @Test func browsersAndWorkAppsTeachComputerFirstWithRealShortcuts() {
        let books = AppPlaybooks.bundled
        for (front, keys) in [("Brave Browser", ["Cmd-L", "Cmd-T", "Cmd-W", "Cmd-Option-Right", "screenshot"]), ("Microsoft Edge", ["Cmd-L"]), ("Arc", ["Cmd-T"]), ("Google Chrome", ["Cmd-L", "Cmd-Option-Right"]),
                              ("Slack", ["Cmd-K", "contenteditable", "explicit user intent"]), ("Notion", ["Cmd-K", "contenteditable"]),
                              ("Microsoft Excel", ["Name Box", "Ctrl-G", "formula bar"]), ("Microsoft Word", ["Cmd-N", "Cmd-B", "Cmd-A"])] {
            let text = books.matching(goal: "", front: front).first?.text ?? ""
            #expect(text.hasPrefix("Route: the driver tools"), "\(front)")
            for key in keys { #expect(text.contains(key), "\(front) \(key)") }
        }
    }

    @Test func excelAndWordSayTheGridIsACanvasAndShowOneTypePerValueOrABatch() {
        for front in ["Microsoft Excel", "Microsoft Word"] {
            let text = AppPlaybooks.bundled.matching(goal: "", front: front).first?.text ?? ""
            #expect(text.contains("canvas") && text.contains("steps [type") && text.contains("press_key return"), "\(front)")
        }
        let excel = AppPlaybooks.bundled.matching(goal: "", front: "Microsoft Excel").first?.text ?? ""
        #expect(excel.contains("press_key return, type \"7\"") && excel.contains("a backslash-n is typed literally") && excel.contains("then read the cells back") && excel.contains("never one character per call") && excel.contains("Ctrl-G or the Name Box"))
    }

    @Test func theNotesPlaybookTeachesRepairInsteadOfDuplicatesAndNamesRealCommands() throws {
        let text = AppPlaybooks.bundled.matching(goal: "", front: "Notes").first?.text ?? ""
        for key in ["update-note", "delete-note", "append-to-note", "Recently Deleted", "find-notes before create-note", "Never create a second note"] { #expect(text.contains(key), "\(key)") }
        let map = try #require(AppMapStore.bundled.first { $0.bundleID == "com.apple.Notes" })
        for name in ["update-note", "delete-note", "append-to-note", "create-note", "find-notes", "read-note"] { #expect(map.command(named: name) != nil && text.contains(name), "\(name)") }
    }

    @Test func theNotesPlaybookFormatsSelectedLinesThroughTheFormatMenuAndReadsBack() {
        let text = AppPlaybooks.bundled.matching(goal: "", front: "Notes").first?.text ?? ""
        for key in ["create-note first", "\"Format > Title\"", "\"Format > Bulleted List\"", "Never select all", "Read the body back", "cmd+b or Format > Font > Bold", "cmd+shift+7", "Typing \"- \" makes a dashed list"] { #expect(text.contains(key), "\(key)") }
    }

    @Test func theTextEditPlaybookNamesSaveAsNotDuplicateAndBoldsTheWholeHeadingLine() {
        let text = AppPlaybooks.bundled.matching(goal: "", front: "TextEdit").first?.text ?? ""
        for key in ["\"Save As...\"", "Cmd-Shift-Option-S", "Cmd-Shift-S is Duplicate", "Cmd-N, type, Cmd-S", ".rtf with the files tool only when the user only needs the file", "never a hand-written .rtf plus open or osascript", "Never write a .txt", "select its whole line", "read back that full line's font", "Cmd-Shift-G, type the folder path, Return, Save; confirm the file exists", "Never adopt a restored window (Untitled N) or save over another document"] { #expect(text.contains(key), "\(key)") }
    }

    @Test func everyBrowserPlaybookChecksWindowsBeforeOpeningOneAndCleansUpItsExtras() {
        for front in ["Safari", "Brave Browser", "Google Chrome", "Microsoft Edge", "Arc"] {
            let text = AppPlaybooks.bundled.matching(goal: "", front: front).first?.text ?? ""
            #expect(text.contains("check list_windows; launch with urls already opens one. Close any extra window or tab you created before finishing, and report side effects."), "\(front)")
        }
    }

    @Test func theNotionPlaybookDoesNotPromiseTheTitleReturnOrMarkdownShortcuts() {
        let text = AppPlaybooks.bundled.matching(goal: "", front: "Notion").first?.text ?? ""
        for key in ["Return or Down", "\"/heading 1\"", "\"/to-do\"", "real keys", "Read after each block", "Never delete or move pages", "test draft", "only on the user's ask"] { #expect(text.contains(key), "\(key)") }
        #expect(!text.contains("Typing in blocks triggers") && !text.contains("type the title, Return, then"))
    }

    @Test func bundledPlaybooksAreFoundForTheCommonApps() {
        for (front, bundle) in [("Mail", "com.apple.mail"), ("Finder", "com.apple.finder"), ("System Settings", "com.apple.systempreferences"), ("Safari", "com.apple.Safari"), ("Notes", "com.apple.Notes"), ("Calendar", "com.apple.iCal")] {
            #expect(AppPlaybooks.bundled.matching(goal: "", front: front).first?.bundleID == bundle)
        }
    }

    @Test func everyMessagingPlaybooksAppIsOneTheGateKnowsSendsOnReturnOrIsAMailClient() {
        let messaging = AppPlaybooks.tokens("chat chats dm channel messages sms mail email meeting")
        let apps = AppPlaybooks.bundled.all.filter { !$0.words.isDisjoint(with: messaging) }.map { $0.bundleID.lowercased() }
        #expect(apps.count >= 5)
        for app in apps { #expect(KnownApps.chat.contains(app) || KnownApps.mail.contains(app), "\(app) has a messaging playbook but Return there sends unasked") }
    }
}
