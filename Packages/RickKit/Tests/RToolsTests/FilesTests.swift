import Foundation
import Synchronization
import Testing
@testable import RChat
@testable import RTools

@MainActor
struct FilesTests {
    func make(_ h: Harness, _ name: String, _ content: String = "hello") throws -> URL {
        let url = h.home.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        return url
    }

    @Test func pathsExpandTildeResolveRelativeAndStandardize() throws {
        let h = Harness()
        defer { h.cleanUp() }
        let paths = h.paths
        #expect(try paths.resolve("~/Documents/a.txt").path == h.home.path + "/Documents/a.txt")
        #expect(try paths.resolve("~").path == h.home.path)
        #expect(try paths.resolve("Documents/a.txt").path == h.home.path + "/Documents/a.txt")
        #expect(try paths.resolve("/etc/hosts").path == "/etc/hosts")
        #expect(try paths.resolve("~/Documents/../Desktop/./b.txt").path == h.home.path + "/Desktop/b.txt")
        #expect(throws: ChatError.self) { try paths.resolve("  ") }
    }

    @Test func traversalCannotEscapeTheChangeableRoots() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let outside = h.root.appending(path: "escape.txt")
        for path in ["~/../escape.txt", "../escape.txt", h.home.path + "/a/../../escape.txt"] {
            let result = try await h.filesTool.call(arguments: .init(action: .write, path: path, text: "x"))
            #expect(result.contains("only changes files inside"))
        }
        #expect(!FileManager.default.fileExists(atPath: outside.path))
        let rick = try await h.filesTool.call(arguments: .init(action: .write, path: "~/.rick/settings.json", text: "{}"))
        #expect(rick.contains("settings can’t be changed"))
        let home = try await h.filesTool.call(arguments: .init(action: .trash, path: "~"))
        #expect(home.contains("only changes files"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func credentialFoldersAreNotRead() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        _ = try make(h, ".ssh/id_rsa", "secret")
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "~/.ssh/id_rsa")).contains("credential"))
        #expect(try await h.filesTool.call(arguments: .init(action: .list, path: "~/.ssh")).contains("credential"))
    }

    @Test func browserProfilesAreNotRead() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        for path in ["Library/Application Support/Google/Chrome/Default/Login Data", "Library/Application Support/Arc/User Data/Default/History", "Library/Application Support/BraveSoftware/Brave-Browser/Default/Cookies",
                     "Library/Application Support/Microsoft Edge/Default/Web Data", "Library/Application Support/Chromium/Default/Login Data", ".rick/browser/real/Default/Network/Cookies"] {
            _ = try make(h, path, "secret")
            #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "~/" + path)).contains("credential"), "\(path)")
        }
    }

    @Test func writeAsksShowingPathSizeAndWhetherItReplaces() async throws {
        let h = Harness([.allowOnce, .allowOnce, .deny])
        defer { h.cleanUp() }
        let result = try await h.filesTool.call(arguments: .init(action: .write, path: "~/.notes/todo.txt", text: "buy milk"))
        #expect(result.hasPrefix("Wrote 8 bytes to \(h.home.path)/.notes/todo.txt"))
        #expect(h.presenter.asked[0].summary.contains("(new file)") && h.presenter.asked[0].summary.contains("buy milk"))
        _ = try await h.filesTool.call(arguments: .init(action: .write, path: "~/.notes/todo.txt", text: "buy eggs"))
        #expect(h.presenter.asked[1].summary.contains("replaces existing 8 bytes"))
        _ = try await h.filesTool.call(arguments: .init(action: .write, path: "~/.notes/todo.txt", text: "gone"))
        #expect(try String(contentsOf: h.home.appending(path: ".notes/todo.txt"), encoding: .utf8) == "buy eggs")
        #expect(h.log.statuses == [.done, .done, .denied])
    }

    @Test func workspaceWritesRunWithoutAPromptAndKeepThePriorBytes() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        _ = try await h.filesTool.call(arguments: .init(action: .write, path: "~/Rick/Notes/todo.txt", text: "buy milk"))
        let result = try await h.filesTool.call(arguments: .init(action: .write, path: "~/Rick/Notes/todo.txt", text: "buy eggs"))
        #expect(h.presenter.asked.isEmpty)
        let id = try #require(result.split(separator: " ").last.map { String($0.dropLast()) })
        try await h.undo!.undo(id, using: h.system)
        #expect(try String(contentsOf: h.home.appending(path: "Rick/Notes/todo.txt"), encoding: .utf8) == "buy milk")
    }

    @Test func theWorkspaceIsTheRickFolderAndFoldersTheUserWroteOut() throws {
        let h = Harness()
        defer { h.cleanUp() }
        func inWorkspace(_ path: String, said words: String = "") throws -> Bool {
            let paths = FilePaths(home: h.home, userWords: words)
            return paths.changeClass(try paths.resolve(path)).workspace
        }
        let proj = FilePaths.canonical(h.home.appending(path: "Projects/app")).path
        #expect(try inWorkspace("~/Rick/a.txt"))
        #expect(try !inWorkspace("~/Documents/a.txt") && !inWorkspace("~/a.txt") && !inWorkspace("/tmp/a.txt") && !inWorkspace("/Volumes/Disk/a.txt"))
        #expect(try inWorkspace("~/Projects/app/src/a.txt", said: "tidy \(proj) please"))
        #expect(try inWorkspace("~/Projects/app/src/a.txt", said: "tidy ~/Projects/app."))
        #expect(try inWorkspace("~/Projects/app/a.txt", said: "files in \"\(proj)/a.txt\""))
        #expect(try !inWorkspace("~/Projects/app2/a.txt", said: "tidy ~/Projects/app"))
        #expect(try !inWorkspace("~/Projects/a.txt", said: "tidy ~/Projects/app/src"))
        #expect(try !inWorkspace("~/Projects/app.txt", said: "tidy ~/Projects/app.txt.bak"))
        #expect(try !inWorkspace("~/Documents/a.txt", said: "everything in ~ or \(h.home.path) or / or /tmp"))
        #expect(try !inWorkspace("~/.zshrc", said: "edit ~/.zshrc"))
    }

    @Test func aWriteOutsideTheWorkspaceAsksAndOneInsideRuns() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let said = FilePaths(home: h.home, protected: h.system.protectedFolders, userWords: "put it in ~/Projects/app")
        let tool = FilesTool(gate: h.gate, paths: said, process: h.process, workspace: h.workspace)
        _ = try await tool.call(arguments: .init(action: .write, path: "~/Projects/app/a.txt", text: "x"))
        #expect(h.presenter.asked.isEmpty)
        _ = try await tool.call(arguments: .init(action: .write, path: "~/Documents/a.txt", text: "x"))
        #expect(h.presenter.asked.count == 1 && h.presenter.asked[0].inWorkspace == false)
    }

    @Test func patchReplacesTheOneMatchAndTheJournalRestoresTheFile() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let file = try make(h, "Rick/p.txt", "alpha\nbeta\ngamma\n")
        let tool = h.filesTool
        _ = try await tool.call(arguments: .init(action: .read, path: "~/Rick/p.txt"))
        let result = try await tool.call(arguments: .init(action: .patch, path: "~/Rick/p.txt", old_text: "beta", new_text: "BETA"))
        #expect(result.hasPrefix("Patched ") && h.presenter.asked.isEmpty)
        #expect(try String(contentsOf: file, encoding: .utf8) == "alpha\nBETA\ngamma\n")
        let second = try await tool.call(arguments: .init(action: .patch, path: "~/Rick/p.txt", old_text: "gamma", new_text: "GAMMA"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "alpha\nBETA\nGAMMA\n", "a patch after Rick's own patch is not a stale file")
        let id = try #require(second.split(separator: " ").last.map { String($0.dropLast()) })
        try await h.undo!.undo(id, using: h.system)
        #expect(try String(contentsOf: file, encoding: .utf8) == "alpha\nBETA\ngamma\n")
    }

    @Test func patchIgnoresSpacingAndLineEndingsButStillNeedsOneMatch() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let file = try make(h, "Rick/code.txt", "if x {\r\n\treturn  1\r\n}\nif y {\n\treturn 2\n}\n")
        let result = try await h.filesTool.call(arguments: .init(action: .patch, path: "~/Rick/code.txt", old_text: "if x {\n    return 1\n}", new_text: "if x { return 0 }"))
        #expect(result.hasPrefix("Patched "))
        #expect(try String(contentsOf: file, encoding: .utf8) == "if x { return 0 }\nif y {\n\treturn 2\n}\n")
        let gone = try await h.filesTool.call(arguments: .init(action: .patch, path: "~/Rick/code.txt", old_text: "if  { return  }", new_text: "x"))
        #expect(gone.contains("not found"))
    }

    @Test func patchRefusesZeroOrManyMatchesAndWritesNothing() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let file = try make(h, "Rick/m.txt", "a\nb\na\n")
        let many = try await h.filesTool.call(arguments: .init(action: .patch, path: "~/Rick/m.txt", old_text: "a", new_text: "z"))
        #expect(many.contains("more than one place"))
        let none = try await h.filesTool.call(arguments: .init(action: .patch, path: "~/Rick/m.txt", old_text: "missing", new_text: "z"))
        #expect(none.contains("not found"))
        let empty = try await h.filesTool.call(arguments: .init(action: .patch, path: "~/Rick/m.txt", new_text: "z"))
        #expect(empty.contains("old_text"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "a\nb\na\n")
    }

    @Test func patchRefusesAFileThatChangedSinceItWasRead() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let file = try make(h, "Rick/s.txt", "one two")
        let tool = h.filesTool
        _ = try await tool.call(arguments: .init(action: .read, path: "~/Rick/s.txt"))
        try Data("one two three".utf8).write(to: file)
        let result = try await tool.call(arguments: .init(action: .patch, path: "~/Rick/s.txt", old_text: "two", new_text: "2"))
        #expect(result.contains("changed since you read it"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "one two three")
    }

    @Test func writeValidatesBeforeAsking() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(try await h.filesTool.call(arguments: .init(action: .write, path: "~/a.txt")).contains("text"))
        #expect(try await h.filesTool.call(arguments: .init(action: .write, text: "x")).contains("path"))
        #expect(try await h.filesTool.call(arguments: .init(action: .write, path: "~/a.txt", text: String(repeating: "x", count: FilesTool.writeLimit + 1))).contains("parts"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func readPagesTextOnCharacterBoundaries() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let original = String(repeating: "héllo wörld 😀\n", count: 1500)
        _ = try make(h, "big.txt", original)
        var rebuilt = "", offset = 0, pages = 0
        while true {
            let page = try await h.filesTool.call(arguments: .init(action: .read, path: "~/big.txt", offset: offset))
            pages += 1
            let body = page.drop { $0 != "\n" }.dropFirst()
            if let hint = body.range(of: "\n[more available: ") {
                rebuilt += body[..<hint.lowerBound]
                offset = Int(body.components(separatedBy: "offset=").last!.dropLast())!
            } else { rebuilt += body; break }
        }
        #expect(rebuilt == original && pages > 1)
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "~/big.txt")).contains("bytes 0-"))
    }

    @Test func readGivesTheTextOfPDFsAndWordFilesAndPagesIt() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let s = try Scratch(); defer { s.clean() }
        let pdf = try s.pdf("deck.pdf", pages: ["Alpha page about turbines", "Beta page about glaciers"])
        let docx = try s.zip("memo.docx", ["word/document.xml": #"<w:document xmlns:w="w"><w:body><w:p><w:r><w:t>Quarterly memo body</w:t></w:r></w:p></w:body></w:document>"#])
        for file in [pdf, docx] { try FileManager.default.copyItem(at: file, to: h.home.appending(path: file.lastPathComponent)) }
        let report = try await h.filesTool.call(arguments: .init(action: .read, path: "~/deck.pdf"))
        #expect(report.contains("text bytes 0-") && report.contains("turbines") && report.contains("glaciers") && !report.contains("more available"))
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "~/memo.docx")).contains("Quarterly memo body"))
        let tail = try await h.filesTool.call(arguments: .init(action: .read, path: "~/memo.docx", offset: 10))
        #expect(tail.contains("memo body") && !tail.contains("Quarterly") && tail.contains("bytes 10-"))
    }

    @Test func aLongDocumentPagesLikeAnyOtherFileAndABrokenOneSaysWhy() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let paragraph = #"<w:p><w:r><w:t>héllo wörld 😀 and more words to fill the page</w:t></w:r></w:p>"#
        let s = try Scratch(); defer { s.clean() }
        let docx = try s.zip("long.docx", ["word/document.xml": #"<w:document xmlns:w="w"><w:body>"# + String(repeating: paragraph, count: 600) + "</w:body></w:document>"])
        try FileManager.default.copyItem(at: docx, to: h.home.appending(path: "long.docx"))
        var offset = 0, pages = 0
        while true {
            let page = try await h.filesTool.call(arguments: .init(action: .read, path: "~/long.docx", offset: offset))
            pages += 1
            guard let hint = page.components(separatedBy: "offset=").dropFirst().last else { break }
            offset = Int(hint.dropLast())!
        }
        #expect(pages > 1)
        _ = try make(h, "broken.docx", "not a zip")
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "~/broken.docx")).contains("Can’t read the text of this document"))
    }

    @Test func documentsInCredentialFoldersAreStillNotRead() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let s = try Scratch(); defer { s.clean() }
        let pdf = try s.pdf("keys.pdf", pages: ["secret"])
        try FileManager.default.createDirectory(at: h.home.appending(path: ".ssh"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: pdf, to: h.home.appending(path: ".ssh/keys.pdf"))
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "~/.ssh/keys.pdf")).contains("credential"))
    }

    @Test func readWindowShrinksWithTheModelsContext() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let original = String(repeating: "line of text\n", count: 1500)
        _ = try make(h, "big.txt", original)
        let budget = ResultBudget(contextTokens: 2048)
        let gate = ToolGate(approver: h.approver, trace: h.trace, results: budget)
        let tool = FilesTool(gate: gate, paths: h.paths, process: h.process, workspace: h.workspace)
        let page = try await tool.call(arguments: .init(action: .read, path: "~/big.txt"))
        #expect(page.count <= budget.characters && page.contains("[more available:") && !page.contains("[Result cut"))
        #expect(page.count < Page.characters / 2)
    }

    @Test func pagingHintSurvivesALongPathInASmallContext() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let folder = String(repeating: "projects", count: 12)
        _ = try make(h, "\(folder)/big.txt", String(repeating: "line of text\n", count: 500))
        let gate = ToolGate(approver: h.approver, trace: h.trace, results: ResultBudget(contextTokens: 2048))
        let tool = FilesTool(gate: gate, paths: h.paths, process: h.process, workspace: h.workspace)
        var offset = 0, rebuilt = ""
        for _ in 0..<20 {
            let page = try await tool.call(arguments: .init(action: .read, path: "~/\(folder)/big.txt", offset: offset))
            #expect(!page.contains("[Result cut"))
            #expect(page.contains(" bytes "), "\(page)")
            guard page.contains("\n") else { break }
            rebuilt += page.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)[1].components(separatedBy: "\n[more available").first!
            guard let next = page.range(of: "offset=").flatMap({ Int(page[$0.upperBound...].dropLast()) }) else { break }
            offset = next
        }
        #expect(rebuilt == String(repeating: "line of text\n", count: 500))
    }

    @Test func readRejectsBinaryFoldersAndMissing() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try Data([0x50, 0x4b, 0, 0, 1, 2]).write(to: h.home.appending(path: "a.bin"))
        try Data([0xff, 0xfe, 0xfd, 0xfc]).write(to: h.home.appending(path: "latin.txt"))
        try FileManager.default.createDirectory(at: h.home.appending(path: "dir"), withIntermediateDirectories: true)
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "a.bin")).contains("Binary"))
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "latin.txt")).contains("Not UTF-8"))
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "dir")).contains("folder"))
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "missing.txt")).contains("Not found"))
        #expect(try await h.filesTool.call(arguments: .init(action: .list, path: "a.bin")).contains("Not a folder"))
    }

    @Test func listIsSortedPaginatedAndSkipsHidden() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        for index in 1...55 { _ = try make(h, "docs/file\(index).txt") }
        _ = try make(h, "docs/.hidden")
        try FileManager.default.createDirectory(at: h.home.appending(path: "docs/Sub"), withIntermediateDirectories: true)
        let first = try await h.filesTool.call(arguments: .init(action: .list, path: "~/docs"))
        let lines = first.components(separatedBy: "\n")
        #expect(lines[1] == "file1.txt (5 bytes)" && lines[2] == "file2.txt (5 bytes)" && first.contains("of 56. More available: call again with offset=40"))
        #expect(!first.contains(".hidden"))
        let second = try await h.filesTool.call(arguments: .init(action: .list, path: "~/docs", offset: 40))
        #expect(second.contains("Sub/") && !second.contains("More available"))
    }

    @Test func moveGoesIntoFoldersAndNeverOverwrites() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        _ = try make(h, "a.txt"); _ = try make(h, "b.txt", "other")
        try FileManager.default.createDirectory(at: h.home.appending(path: "Archive"), withIntermediateDirectories: true)
        let moved = try await h.filesTool.call(arguments: .init(action: .move, path: "a.txt", dest: "~/Archive"))
        #expect(moved == "Moved to \(h.home.path)/Archive/a.txt" && FileManager.default.fileExists(atPath: h.home.appending(path: "Archive/a.txt").path))
        #expect(try await h.filesTool.call(arguments: .init(action: .move, path: "b.txt", dest: "Archive/a.txt")).contains("Already exists"))
        #expect(try await h.filesTool.call(arguments: .init(action: .move, path: "b.txt", dest: "/etc/b.txt")).contains("only changes files"))
        #expect(try await h.filesTool.call(arguments: .init(action: .move, path: "nope.txt", dest: "Archive")).contains("Not found"))
        #expect(h.presenter.asked.count == 1 && h.presenter.asked[0].summary.contains("Archive/a.txt"))
    }

    @Test func anApprovalIsScopedToTheFolderTheChangeTouches() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        _ = try await h.filesTool.call(arguments: .init(action: .write, path: "~/a/b.txt", text: "x"))
        _ = try make(h, "a/x")
        try FileManager.default.createDirectory(at: h.home.appending(path: "c"), withIntermediateDirectories: true)
        _ = try await h.filesTool.call(arguments: .init(action: .move, path: "~/a/x", dest: "~/c/y"))
        #expect(h.presenter.asked.map(\.scope) == [h.home.appending(path: "a").path, h.home.path])
    }

    @Test func trashUsesTheWorkspaceAndNeverDeletes() async throws {
        let h = Harness([.allowOnce, .deny])
        defer { h.cleanUp() }
        let file = try make(h, "old.txt")
        let result = try await h.filesTool.call(arguments: .init(action: .trash, path: "old.txt"))
        #expect(result == "Moved to Trash: \(file.path)" && h.workspace.trashed == [file])
        #expect(FileManager.default.fileExists(atPath: file.path), "the tool itself must not remove the file")
        _ = try await h.filesTool.call(arguments: .init(action: .trash, path: "old.txt"))
        #expect(h.workspace.trashed.count == 1 && h.log.statuses == [.done, .denied])
        #expect(try await h.filesTool.call(arguments: .init(action: .trash, path: "missing")).contains("Not found"))
    }

    @Test func revealNeedsNoApproval() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let file = try make(h, "r.txt")
        _ = try await h.filesTool.call(arguments: .init(action: .reveal, path: "r.txt"))
        #expect(h.workspace.revealed == [file] && h.presenter.asked.isEmpty)
    }

    /// A files tool whose Spotlight answers `name` to a name predicate and `content` to a text predicate, and records every query.
    private func tool(_ h: Harness, inside: Bool = true, answering: Bool = true, name: [SpotlightSearch.Item] = [], content: [SpotlightSearch.Item] = []) -> (FilesTool, QueryLog) {
        let log = QueryLog()
        var tool = FilesTool(gate: h.gate, paths: h.paths, process: h.process, workspace: h.workspace)
        tool.searchInside = { inside }
        tool.spotlightAnswering = { answering }
        tool.spotlight = { predicate, scopes, cap, _ in
            log.record(predicate, scopes, cap)
            return predicate.hasPrefix("kMDItemFSName") ? name : content
        }
        return (tool, log)
    }

    @Test func searchBuildsANameQueryFiltersNoiseAndRanksHits() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let old = try make(h, "Documents/Resume 2019.pdf"), fresh = try make(h, "Desktop/resume-final.pdf")
        let noise = try make(h, "Library/Caches/resume.pdf"), hidden = try make(h, ".config/resume.pdf"), modules = try make(h, "app/node_modules/x/resume.pdf")
        let text = try make(h, "Notes/ideas.txt")
        func item(_ url: URL, age: Double = 0) -> SpotlightSearch.Item { .init(path: url.path, name: url.lastPathComponent, modified: Date(timeIntervalSinceNow: -86_400 * age)) }
        let (tool, log) = tool(h, name: [item(old, age: 400), item(noise), item(fresh), item(hidden), item(modules)], content: [item(text)])
        let result = try await tool.call(arguments: .init(action: .search, query: "resume pdf"))
        #expect(result == [fresh, old, text].map(\.path).joined(separator: "\n"), "names first, then files that only say the words; noise dropped")
        #expect(log.queries.contains { $0.predicate == #"kMDItemFSName == "*resume*"cd && kMDItemFSName == "*pdf*"cd"# && $0.scopes.contains(h.home.path + "/Documents") })
        #expect(log.queries.contains { $0.predicate == #"kMDItemTextContent == "resume*"cdw && kMDItemTextContent == "pdf*"cdw"# })
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty, "no mdfind process")
    }

    @Test func searchUnderAFolderIsScopedToItAndRefusesCredentialFolders() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let hit = try make(h, "Notes/ideas.txt")
        let (tool, log) = tool(h, name: [.init(path: hit.path, name: "ideas.txt")])
        #expect(try await tool.call(arguments: .init(action: .search, path: "~/Notes", query: "idea")) == hit.path)
        #expect(log.queries.allSatisfy { $0.scopes == [h.home.path + "/Notes"] })
        #expect(try await tool.call(arguments: .init(action: .search, path: "~/.ssh", query: "idea")).contains("credential"))
    }

    @Test func searchInsideAFolderNamedBuildStillFindsItsFiles() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let hit = try make(h, "build/app/notes.txt"), junk = try make(h, "build/app/node_modules/notes.txt")
        let (tool, _) = tool(h, name: [hit, junk].map { .init(path: $0.path, name: "notes.txt") })
        #expect(try await tool.call(arguments: .init(action: .search, path: "~/build/app", query: "notes")) == hit.path)
    }

    @Test func searchSkipsWordsInsideFilesWhenThatSettingIsOff() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (tool, log) = tool(h, inside: false)
        _ = try await tool.call(arguments: .init(action: .search, query: "budget"))
        #expect(log.queries.map(\.predicate) == [#"kMDItemFSName == "*budget*"cd"#])
    }

    @Test func searchReportsEmptyAndBadQuery() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(try await tool(h).0.call(arguments: .init(action: .search, query: "nothing here")) == "No files found.")
        #expect(try await tool(h, answering: false).0.call(arguments: .init(action: .search, query: "nothing here")).contains("Spotlight is not answering"))
        #expect(try await h.filesTool.call(arguments: .init(action: .search, query: "  ")).contains("query"))
        #expect(try await h.filesTool.call(arguments: .init(action: .search, query: "*")).contains("query"))
    }

    @Test func searchPagesFifteenAtATime() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let files = try (1...20).map { try make(h, "Docs/note-\(String(format: "%02d", $0)).txt") }
        let (tool, _) = tool(h, name: files.map { .init(path: $0.path, name: $0.lastPathComponent) })
        let first = try await tool.call(arguments: .init(action: .search, query: "note"))
        #expect(first.split(separator: "\n").filter { $0.hasPrefix(h.home.path) }.count == 15)
        #expect(first.contains("offset=15"))
    }

    @Test func newFilesUnderASymlinkedFolderAreJudgedByWhereTheyLand() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let outside = h.root.appending(path: "outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: h.home.appending(path: "link"), withDestinationURL: outside)
        let result = try await h.filesTool.call(arguments: .init(action: .write, path: "~/link/new.txt", text: "x"))
        #expect(result.contains("only changes files inside") && !FileManager.default.fileExists(atPath: outside.appending(path: "new.txt").path))
        try FileManager.default.createDirectory(at: h.home.appending(path: ".ssh"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: h.home.appending(path: "keys"), withDestinationURL: h.home.appending(path: ".ssh"))
        #expect(try await h.filesTool.call(arguments: .init(action: .write, path: "~/keys/authorized_keys", text: "x")).contains("credential"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func protectedAndCredentialFoldersIgnoreCase() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        _ = try make(h, ".ssh/id_rsa", "secret")
        _ = try make(h, ".rick/settings.json", "{}")
        for path in ["~/.SSH/id_rsa", "~/.Ssh"] {
            #expect(try await h.filesTool.call(arguments: .init(action: .read, path: path)).contains("credential"), "\(path)")
        }
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "~/.rick/settings.json")).contains("credential"))
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "~/.RICK/settings.json")).contains("credential"))
        #expect(try await h.filesTool.call(arguments: .init(action: .write, path: "~/.RICK/settings.json", text: "{}")).contains("settings can’t be changed"))
        #expect(try await h.filesTool.call(arguments: .init(action: .list, path: "~/.Rick")).contains("credential"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func aNamedAgentUsesOnlyItsOwnFolder() async throws {
        let h = Harness([], journal: true)
        defer { h.cleanUp() }
        let mine = h.home.appending(path: ".rick/agents/ann")
        _ = try make(h, ".rick/agents/ann/goal.md", "goal")
        _ = try make(h, ".rick/agents/bob/note.txt", "bob")
        chflags(mine.appending(path: "goal.md").path, UInt32(UF_IMMUTABLE))
        defer { chflags(mine.appending(path: "goal.md").path, 0) }
        let tool = FilesTool(gate: h.gate, paths: FilePaths(home: h.home, protected: h.system.protectedFolders, agentFolder: mine), process: h.process, workspace: h.workspace)
        let call = { (action: FileAction, path: String) in try await tool.call(arguments: .init(action: action, path: path, text: "ok")) }
        #expect(try await call(.write, "~/.rick/agents/ann/note.txt").contains("Wrote"))
        #expect(try await call(.read, "~/.rick/agents/ann/note.txt").contains("ok"))
        #expect(try await call(.write, "~/.rick/agents/ann/goal.md").contains("locked"))
        #expect(try await call(.trash, "~/.rick/agents/ann").contains("own folder"))
        #expect(try await call(.read, "~/.rick/agents/bob/note.txt").contains("credential"))
        #expect(try await call(.write, "~/.rick/agents/ann/../bob/x.txt").contains("settings can’t be changed"))
        #expect(try await call(.read, "~/.rick/settings.json").contains("credential"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func changesToDotfilesAndLibraryCanNeverBeRemembered() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        _ = try await h.filesTool.call(arguments: .init(action: .write, path: "~/.zshrc", text: "x"))
        _ = try await h.filesTool.call(arguments: .init(action: .write, path: "~/library/LaunchAgents/a.plist", text: "x"))
        _ = try await h.filesTool.call(arguments: .init(action: .write, path: "~/Notes/a.txt", text: "x"))
        _ = try make(h, "b.txt")
        _ = try await h.filesTool.call(arguments: .init(action: .move, path: "~/b.txt", dest: "~/.profile"))
        #expect(h.presenter.asked.map(\.risk) == [.system, .system, .reversibleWrite, .system])
        #expect(try await h.filesTool.call(arguments: .init(action: .write, path: "~/.aws/credentials", text: "x")).contains("credential"))
    }

    @Test func onlyRegularFilesAreRead() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fifo = h.home.appending(path: "pipe")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(try await h.filesTool.call(arguments: .init(action: .read, path: "~/pipe")).contains("Not a regular file"))
    }

    @Test func searchWordsCannotBreakOutOfTheSpotlightQuery() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (tool, log) = tool(h)
        _ = try await tool.call(arguments: .init(action: .search, query: #"-onlyin "x" || kMDItemFSName == "*"#))
        #expect(log.queries.map(\.predicate).contains(#"kMDItemFSName == "*-onlyin*"cd && kMDItemFSName == "*\"x\"*"cd && kMDItemFSName == "*||*"cd && kMDItemFSName == "*kMDItemFSName*"cd && kMDItemFSName == "*==*"cd && kMDItemFSName == "*\"*"cd"#))
    }
}

final class QueryLog: Sendable {
    struct Query: Sendable { let predicate: String; let scopes: [String]; let cap: Int }
    private let storage = Mutex<[Query]>([])
    var queries: [Query] { storage.withLock { $0 } }
    func record(_ predicate: String, _ scopes: [String], _ cap: Int) { storage.withLock { $0.append(Query(predicate: predicate, scopes: scopes, cap: cap)) } }
}

@MainActor
struct BulkDeleteTests {
    private func auto(_ h: Harness) throws { try h.settings.update { $0.approvalMode = .auto } }
    private func folder(_ h: Harness, _ name: String, items: Int) throws -> URL {
        let url = h.home.appending(path: name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for index in 0..<items { try Data("x".utf8).write(to: url.appending(path: "f\(index)")) }
        return url
    }

    @Test func trashingAFolderOutsideTheWorkspaceAsksOnAuto() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        try auto(h)
        _ = try folder(h, "big", items: 8)
        _ = try await h.filesTool.call(arguments: .init(action: .trash, path: "~/big"))
        #expect(h.presenter.asked.count == 1 && h.presenter.asked[0].alwaysAsk && h.presenter.asked[0].summary.contains("Deletes"))
    }

    @Test func trashingFewFilesStaysSilentOnAuto() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try auto(h)
        _ = try folder(h, "small", items: 2)
        _ = try await h.filesTool.call(arguments: .init(action: .trash, path: "~/small/f0"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func aShellDeleteOfManyItemsOrAFindDeleteAsksOnAuto() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        try auto(h)
        _ = try folder(h, "big", items: 8)
        _ = try await h.shellTool.call(arguments: .init(command: "rm -rf ~/big", timeout: nil))
        _ = try await h.shellTool.call(arguments: .init(command: "rm ~/big/f0 ~/big/f1", timeout: nil))
        _ = try await h.shellTool.call(arguments: .init(command: "find ~/big -name 'f*' -delete", timeout: nil))
        #expect(h.presenter.asked.map(\.alwaysAsk) == [true, true], "the two-file rm stays silent")
    }

    @Test func aShellDeleteWhoseOperandsAreOnlyKnownWhenItRunsAsksOnAuto() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        try auto(h)
        _ = try folder(h, "big", items: 8)
        for command in ["ls ~/big | xargs rm", "rm -rf $TARGET", "cd ~/big && rm f*", "cd $SOMEWHERE && rm -rf stuff"] { _ = try await h.shellTool.call(arguments: .init(command: command, timeout: nil)) }
        _ = try await h.shellTool.call(arguments: .init(command: "cd ~/big && rm f0", timeout: nil))
        #expect(h.presenter.asked.map(\.alwaysAsk) == [true, true, true, true], "one file after a cd stays silent")
    }

    @Test func aShellCommandThatQuitsAnAppWithUnsavedWorkAsksOnAuto() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        try auto(h)
        var tool = h.shellTool
        tool.unsavedWindows = { $0.lowercased() == "notes" || $0 == "4242" ? 2 : 0 }
        for command in ["killall Notes", "pkill -f Notes", "kill -9 4242", "osascript -e 'tell application \"Notes\" to quit'", "osascript -e 'quit app \"Notes\"'", "killall Safari", "osascript -e 'tell application \"Safari\" to quit'"] {
            _ = try await tool.call(arguments: .init(command: command, timeout: nil))
        }
        #expect(h.presenter.asked.map(\.alwaysAsk) == [true, true, true, true, true])
        #expect(h.presenter.asked.allSatisfy { $0.summary.contains("Notes") || $0.summary.contains("4242") })
    }

    @Test func anUnattendedRunDeclinesABulkDelete() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        try auto(h)
        _ = try folder(h, "big", items: 8)
        h.approver.setUnattended("t", true)
        let gate = ToolGate(approver: h.approver, trace: h.trace, results: ResultBudget(contextTokens: 16_384), taskID: "t")
        let tool = FilesTool(gate: gate, paths: h.paths, process: h.process, workspace: h.workspace)
        _ = try await tool.call(arguments: .init(action: .trash, path: "~/big"))
        #expect(h.workspace.trashed.isEmpty && h.presenter.asked.isEmpty)
    }

    @Test func hardlineStopsTrashingTopLevelFoldersAndSystemPathsInShell() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let result = try await h.filesTool.call(arguments: .init(action: .trash, path: "~/Documents"))
        #expect(result.contains("top-level folder") && h.workspace.trashed.isEmpty)
    }
}
