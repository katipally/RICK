import Foundation
import Testing
@testable import RChat
import RHome
import SQLite3
@testable import RTools

private func temporaryFolder() -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "rick-browser-\(UUID().uuidString)").resolvingSymlinksInPath()
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeApp(_ folder: URL, _ name: String, id: String, executable: String = "Runner") throws {
    let contents = folder.appending(path: name + ".app/Contents")
    try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
    try (["CFBundleIdentifier": id, "CFBundleExecutable": executable] as NSDictionary).write(to: contents.appending(path: "Info.plist"))
    let binary = contents.appending(path: "MacOS/" + executable)
    try Data("#!/bin/sh\n".utf8).write(to: binary)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
}

private func makeDatabase(_ url: URL, values: [String]) {
    var db: OpaquePointer?
    sqlite3_open(url.path, &db)
    sqlite3_exec(db, "CREATE TABLE cookies(value TEXT); " + values.map { "INSERT INTO cookies VALUES('\($0)');" }.joined(), nil, nil, nil)
    sqlite3_close(db)
}

private func rows(_ url: URL) -> [String] {
    var db: OpaquePointer?, statement: OpaquePointer?
    defer { sqlite3_finalize(statement); sqlite3_close(db) }
    sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
    sqlite3_prepare_v2(db, "SELECT value FROM cookies ORDER BY rowid", -1, &statement, nil)
    var found: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW { found.append(String(cString: sqlite3_column_text(statement, 0))) }
    return found
}

private func permissions(_ url: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int) ?? -1 }

/// A synthetic user-data folder: the last-used profile holds logins, plus the things a copy must leave behind.
private func makeProfile(_ root: URL, cookies: [String] = ["session=abc"]) throws -> URL {
    let userData = root.appending(path: "User Data")
    let profile = userData.appending(path: "Profile 2")
    for folder in ["Network", "Cache", "Extensions", "Service Worker"] {
        try FileManager.default.createDirectory(at: profile.appending(path: folder), withIntermediateDirectories: true)
    }
    try Data(#"{"profile":{"last_used":"Profile 2"}}"#.utf8).write(to: userData.appending(path: "Local State"))
    makeDatabase(profile.appending(path: "Network/Cookies"), values: cookies)
    makeDatabase(profile.appending(path: "Login Data"), values: ["login"])
    makeDatabase(profile.appending(path: "Web Data"), values: ["form"])
    makeDatabase(profile.appending(path: "History"), values: ["visited"])
    try Data(#"{"browser":{}}"#.utf8).write(to: profile.appending(path: "Preferences"))
    try Data("x".utf8).write(to: profile.appending(path: "Cache/data"))
    try Data("x".utf8).write(to: profile.appending(path: "Extensions/ext"))
    try Data("x".utf8).write(to: profile.appending(path: "Service Worker/sw"))
    return userData
}

struct BrowserLocatorTests {
    @Test func prefersChromeThenEdgeBraveChromium() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try makeApp(folder, "Chromium", id: "org.chromium.Chromium")
        #expect(BrowserLocator.find(in: [folder])?.name == "Chromium")
        try makeApp(folder, "Brave Browser", id: "com.brave.Browser")
        #expect(BrowserLocator.find(in: [folder])?.name == "Brave Browser")
        try makeApp(folder, "Microsoft Edge", id: "com.microsoft.edgemac")
        #expect(BrowserLocator.find(in: [folder])?.name == "Microsoft Edge")
        try makeApp(folder, "Google Chrome", id: "com.google.Chrome")
        let chrome = try #require(BrowserLocator.find(in: [folder]))
        #expect(chrome.name == "Google Chrome" && chrome.support == "Google/Chrome" && chrome.executable.lastPathComponent == "Runner")
    }

    @Test func theBrowserTheUserAgreedToWinsAndNoneAgreedFallsBackToTheFirstInstalled() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try makeApp(folder, "Google Chrome", id: "com.google.Chrome")
        try makeApp(folder, "Brave Browser", id: "com.brave.Browser")
        #expect(BrowserLocator.installed(in: [folder]).map(\.name) == ["Google Chrome", "Brave Browser"])
        #expect(BrowserLocator.find(in: [folder], preferring: { $0 == "Brave Browser" })?.name == "Brave Browser")
        #expect(BrowserLocator.find(in: [folder], preferring: { _ in false })?.name == "Google Chrome")
        #expect(BrowserLocator.find(in: [folder], preferring: { $0 == "Chromium" })?.name == "Google Chrome")
        #expect(BrowserLocator.installed(in: []).isEmpty)
    }

    @Test func refusesPreReleaseChannelsEvenWhenRenamed() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try makeApp(folder, "Google Chrome Beta", id: "com.google.Chrome.beta")
        try makeApp(folder, "Google Chrome Canary", id: "com.google.Chrome.canary")
        try makeApp(folder, "Google Chrome Dev", id: "com.google.Chrome.dev")
        try makeApp(folder, "Google Chrome", id: "com.google.Chrome.beta")
        #expect(BrowserLocator.find(in: [folder]) == nil)
    }

    @Test func missingBrowserTellsTheUserToInstallChrome() {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(BrowserLocator.find(in: [folder]) == nil)
        #expect(BrowserLocator.missing.localizedDescription.contains("install Google Chrome"))
    }
}

struct RealProfileCopyTests {
    @Test func copiesOnlyLoginFilesOwnerOnlyAndOutOfBackups() throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let userData = try makeProfile(root)
        let copy = root.appending(path: "rick/real")
        #expect(try RealProfileCopy.refresh(from: userData, browser: "Chrome", into: copy) == nil)

        let kept = copy.appending(path: "Default")
        for name in ["Network/Cookies", "Login Data"] {
            #expect(FileManager.default.fileExists(atPath: kept.appending(path: name).path), "\(name)")
            #expect(permissions(kept.appending(path: name)) == 0o600, "\(name)")
        }
        for name in ["History", "Cache", "Extensions", "Service Worker", "Web Data", "Preferences"] {
            #expect(!FileManager.default.fileExists(atPath: kept.appending(path: name).path), "\(name)")
        }
        #expect(rows(kept.appending(path: "Network/Cookies")) == ["session=abc"])
        #expect(permissions(copy) == 0o700 && permissions(kept) == 0o700 && permissions(kept.appending(path: "Network")) == 0o700)
        #expect(try copy.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: copy.path).filter { $0.hasSuffix("rick-tmp") }
        #expect(leftovers.isEmpty)
    }

    @Test func autofillAndPermissionFilesAreNeverCopiedAndOlderCopiesLoseThem() throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let userData = try makeProfile(root)
        let copy = root.appending(path: "real")
        let kept = copy.appending(path: "Default")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        for old in ["Web Data", "Preferences"] { try Data("old".utf8).write(to: kept.appending(path: old)) }
        _ = try RealProfileCopy.refresh(from: userData, browser: "Chrome", into: copy)
        #expect(RealProfileCopy.authFiles == ["Network/Cookies", "Cookies", "Login Data"])
        for old in ["Web Data", "Preferences"] { #expect(!FileManager.default.fileExists(atPath: kept.appending(path: old).path), "\(old)") }
        #expect(FileManager.default.fileExists(atPath: kept.appending(path: "Login Data").path))
    }

    @Test func deleteReportsAFolderItCannotRemove() throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path); try? FileManager.default.removeItem(at: root) }
        let copy = root.appending(path: "real")
        try FileManager.default.createDirectory(at: copy.appending(path: "Default"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        #expect(throws: RealProfileError.self) { try RealProfileCopy.delete(copy) }
        #expect(FileManager.default.fileExists(atPath: copy.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try RealProfileCopy.delete(copy)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }

    @Test func refreshPicksUpNewLoginsAndDeleteRemovesTheCopy() throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let userData = try makeProfile(root)
        let copy = root.appending(path: "real")
        _ = try RealProfileCopy.refresh(from: userData, browser: "Chrome", into: copy)
        try FileManager.default.removeItem(at: userData.appending(path: "Profile 2/Network/Cookies"))
        makeDatabase(userData.appending(path: "Profile 2/Network/Cookies"), values: ["session=abc", "new=1"])
        _ = try RealProfileCopy.refresh(from: userData, browser: "Chrome", into: copy)
        #expect(rows(copy.appending(path: "Default/Network/Cookies")) == ["session=abc", "new=1"])
        try RealProfileCopy.delete(copy)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        try RealProfileCopy.delete(copy)
    }

    @Test func missingProfileFolderIsReported() {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: RealProfileError.missing("Chrome")) { try RealProfileCopy.refresh(from: root.appending(path: "none"), browser: "Chrome", into: root.appending(path: "real")) }
    }

    @Test func lastUsedProfileIgnoresNamesThatCouldEscape() throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(RealProfileCopy.lastUsedProfile(in: root) == "Default")
        try Data(#"{"profile":{"last_used":"../../etc"}}"#.utf8).write(to: root.appending(path: "Local State"))
        #expect(RealProfileCopy.lastUsedProfile(in: root) == "Default")
        try Data(#"{"profile":{"last_used":"Profile 7"}}"#.utf8).write(to: root.appending(path: "Local State"))
        #expect(RealProfileCopy.lastUsedProfile(in: root) == "Profile 7")
    }

    @Test func lockedProfileFailsWithoutAnEarlierCopyAndReusesOneWithIt() throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let userData = try makeProfile(root)
        let copy = root.appending(path: "real")
        var holder: OpaquePointer?
        sqlite3_open(userData.appending(path: "Profile 2/Network/Cookies").path, &holder)
        sqlite3_exec(holder, "BEGIN EXCLUSIVE", nil, nil, nil)
        defer { sqlite3_exec(holder, "ROLLBACK", nil, nil, nil); sqlite3_close(holder) }

        #expect(throws: RealProfileError.locked("Chrome")) { try RealProfileCopy.refresh(from: userData, browser: "Chrome", into: copy) }
        #expect(!FileManager.default.fileExists(atPath: copy.appending(path: "Default/Login Data").path))
        #expect(!FileManager.default.fileExists(atPath: copy.appending(path: "Default/Network/Cookies.rick-tmp").path))

        sqlite3_exec(holder, "ROLLBACK", nil, nil, nil)
        _ = try RealProfileCopy.refresh(from: userData, browser: "Chrome", into: copy)
        sqlite3_exec(holder, "BEGIN EXCLUSIVE", nil, nil, nil)
        let note = try #require(try RealProfileCopy.refresh(from: userData, browser: "Chrome", into: copy))
        #expect(note.contains("reused the login copy"))
        #expect(rows(copy.appending(path: "Default/Network/Cookies")) == ["session=abc"])
    }
}

struct BrowserPageTests {
    @Test func addressesShownToTheModelHideQueriesFragmentsAndCredentials() {
        #expect(BrowserURL.display("https://user:pw@example.com/a/b?token=SECRET&x=1#frag") == "https://example.com/a/b?...")
        #expect(BrowserURL.display("https://example.com/plain") == "https://example.com/plain")
    }

    @Test func approvalAddressesKeepTheQueryVisibleOrNamedWhateverTheLength() throws {
        let short = try BrowserURL.parse("https://example.com/p?d=secret-data#frag")
        #expect(BrowserURL.approval(short) == "https://example.com/p?d=secret-data#frag")
        let long = try BrowserURL.parse("https://example.com/" + String(repeating: "p", count: 600) + "?d=hidden-middle-data")
        let shown = BrowserURL.approval(long)
        #expect(shown.hasPrefix("https://example.com/ppp") && shown.contains("hidden-middle-data") && shown.contains("includes a query of 20 characters"))
        #expect(shown.count < 450)
    }

    @Test func authorityKeepsHostAndPort() throws {
        #expect(BrowserURL.authority(URL(string: "https://Shop.TEST/x")!) == "shop.test")
        #expect(BrowserURL.authority(URL(string: "http://127.0.0.1:3000/x")!) == "127.0.0.1:3000")
    }

    @Test func parseAcceptsOnlyPlainWebAddresses() throws {
        #expect(try BrowserURL.parse("example.com/x").absoluteString == "https://example.com/x")
        #expect(try BrowserURL.parse("http://127.0.0.1:8000/").host() == "127.0.0.1")
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "chrome://settings", "https://u:p@example.com", "data:text/html,hi", ""] {
            #expect(throws: ChatError.self, "\(bad)") { try BrowserURL.parse(bad) }
        }
    }

    @Test func riskyClicksAreSubmitsLoginsPurchasesAndSends() {
        func element(_ label: String, submit: Bool = false, password: Bool = false, href: String = "") -> ElementInfo {
            ElementInfo(label: label, tag: "button", type: "", href: href, submit: submit, secret: false, formPassword: password, handoff: nil, host: "shop.test")
        }
        #expect(BrowseRisk.isRisky(element("Anything", submit: true)))
        #expect(BrowseRisk.isRisky(element("Next", password: true)))
        for label in ["Buy now", "Place order", "Sign in", "Log in", "Continue with Google", "Pay $20", "Send", "Delete account", "Subscribe"] {
            #expect(BrowseRisk.isRisky(element(label)), "\(label)")
        }
        #expect(BrowseRisk.isRisky(element("Continue", href: "https://shop.test/checkout")))
        for label in ["Read more", "Next page", "Menu", "Search results", "Show details"] {
            #expect(!BrowseRisk.isRisky(element(label)), "\(label)")
        }
        var disguised = element("Next")
        disguised.text = "Buy now"
        #expect(BrowseRisk.isRisky(disguised))
        disguised.label = "Place order"; disguised.text = "Continue"
        #expect(BrowseRisk.isRisky(disguised))
        disguised.label = "Next"; disguised.text = "Next page"
        #expect(!BrowseRisk.isRisky(disguised))
    }

    @Test func windowOffEveryScreenMovesToTheMainOne() {
        let screens = [CGRect(x: 0, y: 25, width: 1440, height: 875), CGRect(x: 1440, y: 0, width: 1920, height: 1080)]
        #expect(ChromiumBrowser.visibleBounds(CGRect(x: 100, y: 100, width: 1200, height: 800), in: screens) == nil)
        #expect(ChromiumBrowser.visibleBounds(CGRect(x: 1500, y: 100, width: 800, height: 600), in: screens) == nil)
        let moved = ChromiumBrowser.visibleBounds(CGRect(x: 5000, y: 100, width: 1200, height: 800), in: screens)
        #expect(moved == CGRect(x: 40, y: 65, width: 1200, height: 795))
        #expect(ChromiumBrowser.visibleBounds(CGRect(x: 0, y: 0, width: 10, height: 10), in: []) == nil)
    }
}

actor FakeBrowser: BrowserDriving {
    var calls: [String] = []
    var page = PageState(tab: "t1", title: "Shop", url: "https://shop.test/")
    var lines: [String] = []
    var handoff: String?
    var cut = false
    var element = ElementInfo(label: "Read more", tag: "a", type: "", href: "", submit: false, secret: false, formPassword: false, handoff: nil, host: "shop.test")
    var snapshots = 0
    var failing: Set<String> = []

    func configure(lines: [String]? = nil, handoff: String? = nil, element: ElementInfo? = nil, cut: Bool = false) {
        if let lines { self.lines = lines }
        self.handoff = handoff; self.cut = cut
        if let element { self.element = element }
    }
    func fail(_ refs: Set<String>) { failing = refs }
    func land(on url: String) { page.url = url }
    func open(_ url: URL, newTab: Bool) async throws -> PageState { calls.append("open \(url.absoluteString) \(newTab)"); return page }
    func snapshot(fresh: Bool) async throws -> PageSnapshot { snapshots += 1; calls.append("snapshot \(fresh)"); return PageSnapshot(state: page, lines: lines, handoff: handoff, cut: cut) }
    func element(_ ref: String) async throws -> ElementInfo { calls.append("element \(ref)"); return element }
    func click(_ ref: String) async throws -> PageState { calls.append("click \(ref)"); return page }
    func type(_ ref: String, text: String, submit: Bool) async throws -> PageState { calls.append("type \(ref) \(text) \(submit)"); if failing.contains(ref) { throw ChatError.invalidRequest("That ref is out of date.") }; return page }
    func select(_ ref: String, option: String) async throws -> PageState { calls.append("select \(ref) \(option)"); return page }
    func scroll(_ direction: String) async throws -> String { calls.append("scroll \(direction)"); return "Scrolled." }
    func wait(text: String?, seconds: Double) async throws -> (found: Bool, state: PageState) { calls.append("wait"); return (text != "missing", page) }
    func tabs() async throws -> [TabInfo] { [TabInfo(id: "t1", title: "Shop", url: "https://shop.test/", current: true), TabInfo(id: "t2", title: "", url: "https://a.test/", current: false)] }
    func switchTab(_ id: String) async throws -> PageState { calls.append("switch \(id)"); return page }
    func closeTab(_ id: String) async throws { calls.append("closeTab \(id)") }
    func close() async { calls.append("close") }
}

@MainActor
struct BrowseToolTests {
    @Test func openingAsksStandardAndLocalAddressesAskHigh() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        let tool = BrowseTool(gate: h.gate, browser: fake)
        let opened = try await tool.call(arguments: .init(action: .open, url: "shop.test/path?token=SECRET"))
        #expect(opened.contains("[t1] Shop") && opened.contains("Use read"))
        #expect(await fake.calls == ["open https://shop.test/path?token=SECRET false"])
        _ = try await tool.call(arguments: .init(action: .open, url: "http://192.168.1.1/admin"))
        #expect(h.presenter.asked.map(\.risk) == [.reversibleWrite, .system])
        #expect(h.presenter.asked[0].key == "browse.open@shop.test" && h.presenter.asked[0].summary.contains("https://shop.test/path?token=SECRET"))
        #expect(!h.log.all.map { "\($0)" }.joined().contains("SECRET"))
    }

    @Test func findRanksNameMatchesAheadOfLooserOnes() {
        let lines = ["Intro", "[e1] link \"Sign up for news\" -> https://shop.test/news", "[e2] button \"Sign up\"", "[e3] input:text \"Email\" value=\"sign up here\"",
                     "[e4] button \"Up to sign\"", "[e5] link \"Help\""]
        #expect(RefLines.find("sign up", in: lines, limit: 10).map { $0.prefix(4) } == ["[e2]", "[e1]", "[e4]", "[e3]"])
        #expect(RefLines.find("SIGN UP", in: lines, limit: 2).count == 2)
        #expect(RefLines.find("   ", in: lines, limit: 5).isEmpty && RefLines.find("zzz", in: lines, limit: 5).isEmpty)
        #expect(RefLines.find("shop.test", in: lines, limit: 5) == [lines[1]])
    }

    @Test func findReadsTextAndChangesReportWhatIsNew() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        await fake.configure(lines: ["Welcome", "[e1] input:text \"Search\"", "[e2] button \"Go\""])
        let tool = BrowseTool(gate: h.gate, browser: fake)
        let found = try await tool.call(arguments: .init(action: .find, text: "search"))
        #expect(found.contains("[e1] input:text \"Search\"") && !found.contains("[e2]"))
        #expect(try await tool.call(arguments: .init(action: .find, text: "nothing")).contains("No control matches"))
        let prose = try await tool.call(arguments: .init(action: .text))
        #expect(prose.contains("Welcome") && !prose.contains("[e1]"))
        #expect(try await tool.call(arguments: .init(action: .click, ref: "e2")).contains("did not change"))
        await fake.configure(lines: ["Welcome", "[e1] input:text \"Search\" value=\"x\"", "[e3] link \"Results\""])
        let summary = try await tool.call(arguments: .init(action: .click, ref: "e2"))
        #expect(summary.contains("1 new, 1 gone, 1 edited") && summary.contains("[e3] link \"Results\"") && !summary.contains("Read again"))
    }

    @Test func fillStopsAtTheFirstFailureAndNamesWhatLanded() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        await fake.fail(["e2"])
        let tool = BrowseTool(gate: h.gate, browser: fake)
        let result = try await tool.call(arguments: .init(action: .fill, fields: [.init(ref: "e1", text: "Ann"), .init(ref: "e2", text: "ann@x.test"), .init(ref: "e3", text: "later")]))
        #expect(result.hasPrefix("Filled e1. Stopped at e2: That ref is out of date."))
        #expect(await fake.calls.filter { $0.hasPrefix("type") } == ["type e1 Ann false", "type e2 ann@x.test false"])
        #expect(h.presenter.asked.count == 1 && h.presenter.asked[0].summary.hasPrefix("Fill 3 fields on shop.test"))
        #expect(try await tool.call(arguments: .init(action: .fill)).contains("fill needs fields"))
    }

    @Test func fillRefusesSecretsBeforeTypingAnything() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        let tool = BrowseTool(gate: h.gate, browser: fake)
        let refused = try await tool.call(arguments: .init(action: .fill, fields: [.init(ref: "e1", text: "Ann"), .init(ref: "e2", text: "sk-live-abcdefghijklmnopqrstuvwxyz123456")]))
        #expect(refused.contains("never types passwords"))
        #expect(await fake.calls.filter { $0.hasPrefix("type") }.isEmpty)
    }

    @Test func longAddressesShowTheirEndsLengthAndThatTheyCarryAQuery() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let tool = BrowseTool(gate: h.gate, browser: FakeBrowser())
        let query = String(repeating: "private", count: 200)
        _ = try await tool.call(arguments: .init(action: .open, url: "https://shop.test/p/start?d=" + query + "&tail=END"))
        _ = try await tool.call(arguments: .init(action: .open, url: "https://shop.test/" + String(repeating: "a", count: 900)))
        let summary = h.presenter.asked[0].summary
        #expect(summary.hasPrefix("Open https://shop.test/p/start?d=private") && summary.contains("&tail=END"))
        #expect(summary.contains("includes a query of \(query.count + 11) characters") && summary.contains("characters)"))
        #expect(summary.count < 450)
        #expect(!h.presenter.asked[1].summary.contains("query") && h.presenter.asked[1].summary.contains("(918 characters)"))
    }

    @Test func rememberedBrowseApprovalsCoverOneSiteOnly() async throws {
        let h = Harness([.alwaysAllow, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        let tool = BrowseTool(gate: h.gate, browser: fake)
        _ = try await tool.call(arguments: .init(action: .click, ref: "e1"))
        _ = try await tool.call(arguments: .init(action: .click, ref: "e2"))
        #expect(h.presenter.asked.count == 1 && h.settings.value.alwaysAllow == ["browse.click@shop.test"])
        await fake.configure(element: ElementInfo(label: "Read more", tag: "a", type: "", href: "", submit: false, secret: false, formPassword: false, handoff: nil, host: "other.test"))
        _ = try await tool.call(arguments: .init(action: .click, ref: "e1"))
        _ = try await tool.call(arguments: .init(action: .type, ref: "e1", text: "hi"))
        #expect(h.presenter.asked.map(\.key) == ["browse.click@shop.test", "browse.click@other.test", "browse.type@other.test"])
    }

    @Test func oldGlobalBrowseKeysNoLongerSkipThePrompt() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        try h.settings.update { $0.alwaysAllow = ["browse.open", "browse.click", "browse.type", "browse.select"] }
        let tool = BrowseTool(gate: h.gate, browser: FakeBrowser())
        _ = try await tool.call(arguments: .init(action: .open, url: "shop.test"))
        _ = try await tool.call(arguments: .init(action: .click, ref: "e1"))
        _ = try await tool.call(arguments: .init(action: .type, ref: "e1", text: "x"))
        _ = try await tool.call(arguments: .init(action: .select, ref: "e1", text: "x"))
        #expect(h.presenter.asked.count == 4)
    }

    @Test func aScopedRequestKeepsItsActionKeyWhenUnscoped() {
        #expect(ApprovalRequest(tool: "browse", action: "click", summary: "", risk: .reversibleWrite).key == "browse.click")
        #expect(ApprovalRequest(tool: "browse", action: "click", summary: "", risk: .reversibleWrite, scope: "a.test:8080").key == "browse.click@a.test:8080")
        #expect(ApprovalRequest(tool: "browse", action: "click", summary: "", risk: .externalEffect, scope: "a.test").key == "browse.click#externalEffect@a.test")
    }

    @Test func addressesThatResolveInsideTheNetworkAskHighAndRedirectsThereAreRefused() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        let tool = BrowseTool(gate: h.gate, browser: fake)
        _ = try await tool.call(arguments: .init(action: .open, url: "http://broadcasthost/"))
        #expect(h.presenter.asked[0].risk == .system && h.presenter.asked[0].summary.contains("on this Mac or your network"))

        await fake.land(on: "http://192.168.1.1/admin")
        let redirected = try await tool.call(arguments: .init(action: .open, url: "https://shop.test/go"))
        #expect(redirected.contains("went to 192.168.1.1") && redirected.contains("left it unread"))
        #expect(await fake.calls.last == "open about:blank false")

        let clicked = try await tool.call(arguments: .init(action: .click, ref: "e1"))
        #expect(clicked.contains("went to 192.168.1.1"))

        // An address the user approved as local stays reachable, on that host and port only.
        await fake.land(on: "http://127.0.0.1:3000/app")
        #expect(try await tool.call(arguments: .init(action: .open, url: "http://127.0.0.1:3000/")).contains("Use read"))
        await fake.configure(element: ElementInfo(label: "Next", tag: "a", type: "", href: "", submit: false, secret: false, formPassword: false, handoff: nil, host: "127.0.0.1:3000"))
        #expect(try await tool.call(arguments: .init(action: .click, ref: "e1")).contains("Read again"))
        await fake.land(on: "http://127.0.0.1:9999/other")
        #expect(try await tool.call(arguments: .init(action: .click, ref: "e1")).contains("went to 127.0.0.1:9999"))
    }

    @Test func readingChecksTheTabsCurrentAddressNotTheOneItWasOpenedAt() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        await fake.configure(lines: ["[e1] link \"Home\""])
        let tool = BrowseTool(gate: h.gate, browser: fake)
        _ = try await tool.call(arguments: .init(action: .open, url: "https://shop.test/"))
        await fake.land(on: "http://192.168.1.1/admin")
        for action in [BrowseAction.read, .text, .find] {
            let reply = try await tool.call(arguments: .init(action: action, text: "Home"))
            #expect(reply.contains("went to 192.168.1.1") && !reply.contains("Home"), "\(action)")
        }
        #expect(await fake.calls.last == "open about:blank false")
    }

    @Test func publicRedirectsAndNonWebPagesPass() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        let tool = BrowseTool(gate: h.gate, browser: fake)
        await fake.land(on: "https://login.shop.test/start")
        #expect(try await tool.call(arguments: .init(action: .open, url: "shop.test")).contains("login.shop.test"))
        await fake.land(on: "about:blank")
        #expect(try await tool.call(arguments: .init(action: .open, url: "shop.test")).contains("Use read"))
    }

    @Test func typedAndChosenTextIsShownInFullOrByItsEndsWithTheCount() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let tool = BrowseTool(gate: h.gate, browser: FakeBrowser())
        let long = "START" + String(repeating: "x", count: 1_500) + "FINISH"
        _ = try await tool.call(arguments: .init(action: .type, ref: "e1", text: "a message of about ninety characters, long enough to be clipped at sixty but not at four hundred."))
        _ = try await tool.call(arguments: .init(action: .type, ref: "e1", text: long))
        _ = try await tool.call(arguments: .init(action: .select, ref: "e1", text: long))
        let asked = h.presenter.asked.map(\.summary)
        #expect(asked[0].contains("not at four hundred.\""))
        #expect(asked[1].contains("START") && asked[1].contains("FINISH") && asked[1].contains("(1511 characters)") && asked[1].count < 600)
        #expect(asked[2].contains("START") && asked[2].contains("FINISH") && asked[2].contains("(1511 characters)"))
    }

    @Test func aClickShowsTheVisibleTextWhenItDiffersFromTheAriaLabel() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        await fake.configure(element: ElementInfo(label: "Next", tag: "button", type: "", href: "", submit: false, secret: false, formPassword: false, handoff: nil, host: "shop.test", text: "Buy now"))
        let tool = BrowseTool(gate: h.gate, browser: fake)
        _ = try await tool.call(arguments: .init(action: .click, ref: "e1"))
        await fake.configure(element: ElementInfo(label: "Next", tag: "button", type: "", href: "", submit: false, secret: false, formPassword: false, handoff: nil, host: "shop.test", text: "next"))
        _ = try await tool.call(arguments: .init(action: .click, ref: "e1"))
        #expect(h.presenter.asked[0].risk == .externalEffect && h.presenter.asked[0].summary.contains("Click \"Next\" (visible text \"Buy now\")"))
        #expect(h.presenter.asked[1].risk == .reversibleWrite && !h.presenter.asked[1].summary.contains("visible text"))
    }

    @Test func enterInAFieldWhoseFormSubmitsAPaymentAsksEvenOnAuto() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        let tool = BrowseTool(gate: h.gate, browser: fake)
        func field(_ submits: String) -> ElementInfo { ElementInfo(label: "Coupon", tag: "input", type: "text", href: "", submit: false, secret: false, formPassword: false, handoff: nil, host: "shop.test", formSubmits: submits) }
        await fake.configure(element: field("Back | Confirm payment"))
        _ = try await tool.call(arguments: .init(action: .type, ref: "e1", text: "SAVE10", submit: true))
        await fake.configure(element: field("Search"))
        _ = try await tool.call(arguments: .init(action: .type, ref: "e1", text: "SAVE10", submit: true))
        await fake.configure(element: field("Confirm payment"))
        _ = try await tool.call(arguments: .init(action: .type, ref: "e1", text: "SAVE10"))
        #expect(h.presenter.asked.map(\.alwaysAsk) == [true, false, false])
    }

    @Test func badAddressesNeverReachTheBrowser() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        let tool = BrowseTool(gate: h.gate, browser: fake)
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "https://user:pw@example.com"] {
            #expect(try await tool.call(arguments: .init(action: .open, url: bad)).contains("http or https"))
        }
        #expect(await fake.calls.isEmpty && h.presenter.asked.isEmpty)
    }

    @Test func readingAsksNothingAndPagesWithinTheContextBudget() async throws {
        for window in [8_192, 16_384] {
            let h = Harness()
            defer { h.cleanUp() }
            let results = ResultBudget(contextTokens: window)
            let fake = FakeBrowser()
            await fake.configure(lines: (1...3_000).map { "[e\($0)] link \"" + String(repeating: "word ", count: 60) + "\"" }, cut: true)
            let page = BrowseTool(gate: ToolGate(approver: h.approver, trace: h.trace, results: results), browser: fake)
            let first = try await page.call(arguments: .init(action: .read))
            #expect(first.count <= results.characters + 200, "window \(window): \(first.count)")
            #expect(first.contains("More available: call again with offset="))
            #expect(first.contains("only its first part") || first.contains("Result cut"))
            let offset = try #require(first.firstMatch(of: /offset=(\d+)/).flatMap { Int($0.1) })
            let next = try await page.call(arguments: .init(action: .read, offset: offset))
            #expect(next.contains("[e\(offset + 1)]"))
            #expect(await fake.calls == ["snapshot true", "snapshot false"])
            #expect(h.presenter.asked.isEmpty)
        }
    }

    @Test func readCanFilterLinesAndSaysWhenNothingMatches() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        await fake.configure(lines: ["# Pricing", "[e1] link \"Contact\"", "plain text"])
        let tool = BrowseTool(gate: h.gate, browser: fake)
        let hit = try await tool.call(arguments: .init(action: .read, text: "contact"))
        #expect(hit.contains("[e1] link") && !hit.contains("plain text"))
        #expect(try await tool.call(arguments: .init(action: .read, text: "zzz")).contains("No line contains"))
        await fake.configure(lines: [])
        #expect(try await tool.call(arguments: .init(action: .read)).contains("no readable text"))
    }

    @Test func clickingAsksStandardUnlessItLooksRisky() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        let tool = BrowseTool(gate: h.gate, browser: fake)
        _ = try await tool.call(arguments: .init(action: .click, ref: "e3"))
        await fake.configure(element: ElementInfo(label: "Place order", tag: "button", type: "submit", href: "", submit: true, secret: false, formPassword: false, handoff: nil, host: "shop.test"))
        _ = try await tool.call(arguments: .init(action: .click, ref: "e4"))
        #expect(h.presenter.asked.map(\.risk) == [.reversibleWrite, .externalEffect])
        #expect(h.presenter.asked[1].key == "browse.click#externalEffect@shop.test" && h.presenter.asked[1].summary.contains("Place order"))
    }

    @Test func aRememberedRiskyClickDoesNotCoverAnOrdinaryOneOnTheSameSite() async throws {
        let h = Harness([.alwaysAllow, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        await fake.configure(element: ElementInfo(label: "Sign in", tag: "button", type: "submit", href: "", submit: true, secret: false, formPassword: true, handoff: nil, host: "bank.test"))
        let tool = BrowseTool(gate: h.gate, browser: fake)
        for _ in 0..<2 { _ = try await tool.call(arguments: .init(action: .click, ref: "e1")) }
        #expect(h.presenter.asked.count == 1 && h.settings.value.alwaysAllow == ["browse.click#externalEffect@bank.test"])
        await fake.configure(element: ElementInfo(label: "Read more", tag: "a", type: "", href: "", submit: false, secret: false, formPassword: false, handoff: nil, host: "bank.test"))
        _ = try await tool.call(arguments: .init(action: .click, ref: "e2"))
        #expect(h.presenter.asked.map(\.key) == ["browse.click#externalEffect@bank.test", "browse.click@bank.test"])
    }

    @Test func passwordPaymentAndPasskeyPagesStopEveryChange() async throws {
        for kind in ["password", "payment", "passkey"] {
            let h = Harness()
            defer { h.cleanUp() }
            let fake = FakeBrowser()
            await fake.configure(lines: ["[e1] input:password \"Password\" [secret: the user types this]"], handoff: kind,
                                 element: ElementInfo(label: "Continue", tag: "button", type: "", href: "", submit: false, secret: false, formPassword: false, handoff: kind, host: "bank.test"))
            let tool = BrowseTool(gate: h.gate, browser: fake)
            let read = try await tool.call(arguments: .init(action: .read))
            #expect(read.contains("Rick stops here") && !read.contains("[e1]"))
            for action in [BrowseAction.click, .type, .select] {
                let result = try await tool.call(arguments: .init(action: action, ref: "e2", text: "x"))
                #expect(result.contains("Rick stops here"), "\(kind) \(action)")
            }
            #expect(h.presenter.asked.isEmpty)
            let calls = await fake.calls
            #expect(!calls.contains { $0.hasPrefix("click") || $0.hasPrefix("type") || $0.hasPrefix("select") })
        }
    }

    @Test func secretFieldsAndSecretLookingTextAreNeverTyped() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        await fake.configure(element: ElementInfo(label: "Card number", tag: "input", type: "text", href: "", submit: false, secret: true, formPassword: false, handoff: nil, host: "shop.test"))
        let tool = BrowseTool(gate: h.gate, browser: fake)
        #expect(try await tool.call(arguments: .init(action: .type, ref: "e1", text: "hello")).contains("never types"))
        await fake.configure(element: ElementInfo(label: "Notes", tag: "input", type: "text", href: "", submit: false, secret: false, formPassword: false, handoff: nil, host: "shop.test"))
        #expect(try await tool.call(arguments: .init(action: .type, ref: "e1", text: "my password is hunter22hunter22")).contains("never types"))
        #expect(try await tool.call(arguments: .init(action: .type, ref: "e1", text: "4111 1111 1111 1111")).contains("never types"))
        #expect(h.presenter.asked.isEmpty)
        #expect(!(await fake.calls.contains { $0.hasPrefix("type ") }))
    }

    @Test func typingAsksAndEnterSubmitsAsHighRisk() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        let tool = BrowseTool(gate: h.gate, browser: fake)
        _ = try await tool.call(arguments: .init(action: .type, ref: "e1", text: "red shoes"))
        _ = try await tool.call(arguments: .init(action: .type, ref: "e1", text: "red shoes", submit: true))
        #expect(h.presenter.asked.map(\.risk) == [.reversibleWrite, .externalEffect])
        #expect(await fake.calls.filter { $0.hasPrefix("type") } == ["type e1 red shoes false", "type e1 red shoes true"])
    }

    @Test func readOnlyTurnsKeepReadsAndRefuseChanges() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        await fake.configure(lines: ["hello"])
        let tool = BrowseTool(gate: ToolGate(approver: h.approver, trace: h.trace, readOnly: true), browser: fake)
        #expect(try await tool.call(arguments: .init(action: .read)).contains("hello"))
        #expect(try await tool.call(arguments: .init(action: .open, url: "example.com")).contains("nothing was changed"))
        #expect(try await tool.call(arguments: .init(action: .click, ref: "e1")).contains("nothing was changed"))
        #expect(await fake.calls.allSatisfy { $0.hasPrefix("snapshot") || $0.hasPrefix("element") })
    }

    @Test func tabsCloseAndUnreadyBrowserReportCleanly() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeBrowser()
        let tool = BrowseTool(gate: h.gate, browser: fake)
        let tabs = try await tool.call(arguments: .init(action: .tabs))
        #expect(tabs.contains("[t1]* Shop") && tabs.contains("[t2] (untitled)"))
        #expect(try await tool.call(arguments: .init(action: .close)).contains("Your own browser was not touched"))
        #expect(await fake.calls == ["close"])
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func withoutAnInstalledBrowserTheToolSaysSoAndReadingNeedsAnOpenPage() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let browser = ChromiumBrowser(root: h.root.appending(path: "browser"), wantsRealProfile: { false }, support: h.root, applications: [h.root],
                                      extraArguments: [], displays: { [] }, idleLimit: .seconds(600))
        let tool = BrowseTool(gate: h.gate, browser: browser)
        #expect(try await tool.call(arguments: .init(action: .open, url: "example.com")).contains("install Google Chrome"))
        #expect(try await tool.call(arguments: .init(action: .read)).contains("No browser is open"))
        #expect(await browser.processID == nil)
    }

    @Test func browseToolIsOfferedOnlyWithABrowser() throws {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(!RickTools.make(h.system, approver: h.approver, trace: h.trace).map(\.name).contains("browse"))
        var system = h.system
        system.browser = ChromiumBrowser(root: h.root.appending(path: "browser"), wantsRealProfile: { false })
        #expect(RickTools.make(system, approver: h.approver, trace: h.trace).map(\.name).contains("browse"))
    }
}

struct CDPConnectionTests {
    /// A scripted browser: answers each command with `reply`, and may push events first.
    private func connect(reply: @escaping @Sendable ([String: Any]) -> [[String: Any]]) -> (CDPConnection, AsyncStream<Data>.Continuation) {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        let link = CDPLink(send: { data in
            let command = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            for message in reply(command) { continuation.yield(try JSONSerialization.data(withJSONObject: message)) }
        }, incoming: stream)
        return (CDPConnection(link), continuation)
    }

    @Test(.timeLimit(.minutes(1))) func theDescriptorPairCarriesCommandsInAndRepliesOutUntilTheChildEnds() async throws {
        let child = try PipeTransport.spawn("/bin/sh", arguments: ["-c", "exec cat <&3 >&4"])
        var replies = child.link.incoming.makeAsyncIterator()
        for id in 1...3 {
            let message = Data(#"{"id":\#(id)}"#.utf8)
            try child.link.send(message)
            #expect(await replies.next() == message)
        }
        await child.finish(grace: .zero)
        #expect(!child.isRunning)
        #expect(await replies.next() == nil)
    }

    @Test func repliesMatchTheirCommandsAndEventsArriveBeforeTheReply() async throws {
        let (connection, _) = connect { command in
            let id = command["id"]!
            return [["method": "Page.frameStartedLoading", "params": ["frameId": "F"], "sessionId": "S"], ["id": id, "result": ["echo": command["method"]!]]]
        }
        let seen = Seen()
        await connection.onEvent { seen.add($0.method + ($0.session ?? "")) }
        let reply = try await connection.send("Browser.getVersion")
        #expect(reply["echo"]?.string == "Browser.getVersion")
        #expect(seen.all == ["Page.frameStartedLoadingS"])
    }

    @Test func protocolErrorsTimeoutsAndClosingFailPendingCommands() async throws {
        let (connection, continuation) = connect { command in
            switch command["method"] as! String {
            case "Bad": return [["id": command["id"]!, "error": ["message": "No target with given id found"]]]
            default: return []
            }
        }
        await #expect(throws: CDPError(message: "No target with given id found")) { try await connection.send("Bad") }
        await #expect(throws: CDPError(message: "Slow timed out.")) { try await connection.send("Slow", timeout: .milliseconds(50)) }
        let waiting = Task { try await connection.send("Hang") }
        try await Task.sleep(for: .milliseconds(50))
        continuation.finish()
        await #expect(throws: CDPError(message: "The browser was closed.")) { try await waiting.value }
        await #expect(throws: CDPError.self) { try await connection.send("After") }
    }

    @Test func cancellingTheCallerEndsTheWait() async throws {
        let (connection, _) = connect { _ in [] }
        let waiting = Task { try await connection.send("Hang", timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
    }
}

private final class Seen: Sendable {
    private let items = NSLock()
    nonisolated(unsafe) private var values: [String] = []
    func add(_ value: String) { items.lock(); values.append(value); items.unlock() }
    var all: [String] { items.lock(); defer { items.unlock() }; return values }
}

struct PageEventsTests {
    private func event(_ method: String, _ params: [String: JSONValue] = [:], session: String? = "S") -> CDPEvent {
        CDPEvent(method: method, params: .object(params), session: session)
    }

    @Test func dialogsAreCappedPerPageKeepingTheNewest() {
        let events = PageEvents()
        for number in 1...50 { _ = events.handle(event("Page.javascriptDialogOpening", ["type": .string("alert"), "message": .string("m\(number)")])) }
        let kept = events.takeDialogs("S")
        #expect(kept.count == PageEvents.dialogLimit && kept.first == "alert \"m41\"" && kept.last == "alert \"m50\"")
        #expect(events.takeDialogs("S").isEmpty)
    }

    @Test func aCrashEndsAPendingLoadSoNothingWaitsForIt() {
        let events = PageEvents()
        _ = events.handle(event("Page.frameStartedLoading", ["frameId": .string("F")]))
        #expect(events.isLoading("F"))
        _ = events.handle(event("Inspector.targetCrashed"))
        #expect(!events.isLoading("F") && events.isCrashed("S"))
        _ = events.handle(event("Page.frameStartedLoading", ["frameId": .string("G")], session: "T"))
        _ = events.handle(event("Page.frameStoppedLoading", ["frameId": .string("G")], session: "T"))
        #expect(!events.isLoading("G"))
    }
}

struct PipeTransportTests {
    private func pid(in file: URL) async throws -> pid_t {
        for _ in 0..<100 {
            if let text = try? String(contentsOf: file, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CDPError(message: "no pid")
    }

    @Test(.timeLimit(.minutes(1))) func finishEndsHelperProcessesNotJustTheMainOne() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appending(path: "helper.pid")
        let child = try PipeTransport.spawn("/bin/sh", arguments: ["-c", "sleep 300 & echo $! > '\(marker.path)'; exec cat <&3 >&4"])
        let helper = try await pid(in: marker)
        #expect(kill(helper, 0) == 0)
        await child.finish(grace: .zero)
        #expect(!child.isRunning && kill(helper, 0) != 0 && kill(-child.pid, 0) != 0)
    }

    @Test(.timeLimit(.minutes(1))) func aCancelledFinishStillWaitsOutItsGraceWithoutSpinning() async throws {
        let child = try PipeTransport.spawn("/bin/sh", arguments: ["-c", "exec sleep 300"])
        let started = ContinuousClock.now
        let task = Task { await child.finish(grace: .seconds(1)) }
        task.cancel()
        await task.value
        #expect(ContinuousClock.now - started >= .seconds(1) && !child.isRunning)
        // A spin re-checks millions of times; a 50 ms sleep, about 20. Load only lowers the count.
        #expect(child.polls.withLock { $0 } < 200)
    }
}

struct BrowserLaunchTests {
    /// A browser that starts and never answers, so a launch stays in flight until something ends it.
    private func hangingBrowser(_ root: URL, support: URL? = nil, real: Bool = false) throws -> ChromiumBrowser {
        let apps = root.appending(path: "apps")
        try makeApp(apps, "Google Chrome", id: "com.google.Chrome")
        try Data("#!/bin/sh\nexec sleep 600\n".utf8).write(to: apps.appending(path: "Google Chrome.app/Contents/MacOS/Runner"))
        return ChromiumBrowser(root: root.appending(path: "browser"), wantsRealProfile: { real }, support: support ?? root.appending(path: "support"), applications: [apps],
                               extraArguments: [], displays: { [] }, idleLimit: .seconds(600))
    }

    private func launched(_ browser: ChromiumBrowser) async throws -> pid_t {
        for _ in 0..<100 {
            if let pid = await browser.processID { return pid }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CDPError(message: "never launched")
    }

    private func message(of task: Task<PageState, any Error>) async -> String {
        do { _ = try await task.value; return "" } catch { return error.localizedDescription }
    }

    @Test(.timeLimit(.minutes(1))) func closingWhileTheBrowserIsStillLaunchingEndsIt() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = try hangingBrowser(root)
        let opening = Task { try await browser.open(URL(string: "https://shop.test/")!, newTab: false) }
        let pid = try await launched(browser)
        await browser.close()
        #expect(kill(pid, 0) != 0 && kill(-pid, 0) != 0)
        #expect(await browser.processID == nil)
        #expect(await message(of: opening).contains("closed while it was starting"))
        #expect(await browser.processID == nil)
    }

    @Test(.timeLimit(.minutes(1))) func revokingDuringARealProfileLaunchStopsItThenDeletesTheCopy() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "support")
        try FileManager.default.createDirectory(at: support.appending(path: "Google"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: try makeProfile(root), to: support.appending(path: "Google/Chrome"))
        let browser = try hangingBrowser(root, support: support, real: true)
        let opening = Task { try await browser.open(URL(string: "https://shop.test/")!, newTab: false) }
        let pid = try await launched(browser)
        let real = root.appending(path: "browser/real")
        #expect(FileManager.default.fileExists(atPath: real.appending(path: "Default/Login Data").path))
        try await browser.revokeRealProfile()
        #expect(kill(pid, 0) != 0 && !FileManager.default.fileExists(atPath: real.path))
        #expect(await message(of: opening).contains("closed while it was starting"))
        #expect(!FileManager.default.fileExists(atPath: real.path) && !FileManager.default.fileExists(atPath: root.appending(path: "browser/clean/Default").path))
    }

    @Test func revokingReportsACopyThatCannotBeDeleted() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appending(path: "browser").path); try? FileManager.default.removeItem(at: root) }
        let browser = try hangingBrowser(root)
        let folder = root.appending(path: "browser")
        try FileManager.default.createDirectory(at: folder.appending(path: "real/Default"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        await #expect(throws: RealProfileError.self) { try await browser.revokeRealProfile() }
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "real").path))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try await browser.revokeRealProfile()
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "real").path))
    }
}
