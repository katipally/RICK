import Foundation
import Testing
@testable import RApps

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
        }
    }

    @Test func bundledPlaybooksAreFoundForTheCommonApps() {
        for (front, bundle) in [("Mail", "com.apple.mail"), ("Finder", "com.apple.finder"), ("System Settings", "com.apple.systempreferences"), ("Safari", "com.apple.Safari"), ("Notes", "com.apple.Notes"), ("Calendar", "com.apple.iCal")] {
            #expect(AppPlaybooks.bundled.matching(goal: "", front: front).first?.bundleID == bundle)
        }
    }
}
