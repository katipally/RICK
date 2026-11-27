import CoreText
import Foundation
import Synchronization
import Testing
@testable import RTools
@testable import RToolsCore

/// A scratch folder with helpers to write the kinds of files the extractor reads.
struct Scratch {
    let folder: URL

    init() throws {
        folder = FilePaths.canonical(FileManager.default.temporaryDirectory).appending(path: "rick-extract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func url(_ name: String) -> URL { folder.appending(path: name) }
    func clean() { try? FileManager.default.removeItem(at: folder) }

    @discardableResult
    func write(_ name: String, _ text: String) throws -> URL { try write(name, data: Data(text.utf8)) }

    @discardableResult
    func write(_ name: String, data: Data) throws -> URL {
        let url = url(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    /// A zip of `files` (entry name to text), made with the system `zip` since the extractor only reads archives.
    @discardableResult
    func zip(_ name: String, _ files: [String: String]) throws -> URL {
        let staging = folder.appending(path: "stage-\(UUID().uuidString)")
        for (entry, text) in files {
            let url = staging.appending(path: entry)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let target = url(name)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-q", "-X", "-r", target.path, "."]
        process.currentDirectoryURL = staging
        try process.run()
        process.waitUntilExit()
        try FileManager.default.removeItem(at: staging)
        return target
    }

    /// An executable script standing in for the `rick` helper.
    func script(_ name: String, _ body: String) throws -> URL {
        let url = try write(name, "#!/bin/sh\n" + body + "\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    func pdf(_ name: String, pages: [String]) throws -> URL {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
        for text in pages {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 72, y: 700)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])), context)
            context.endPDFPage()
        }
        context.closePDF()
        return try write(name, data: data as Data)
    }
}

private func read(_ url: URL, limit: Int = ContentExtractor.textLimit) throws -> ExtractedText { try ContentExtractor.extractInProcess(url, limit: limit) }

@Suite struct ContentExtractorTests {
    @Test func plainTextMarkdownCodeAndCSVAreReadAsTheyAre() throws {
        let s = try Scratch(); defer { s.clean() }
        #expect(try read(s.write("a.txt", "hello world\nsecond line")).text == "hello world\nsecond line")
        let md = try read(s.write("b.md", "intro\n# The Title\nbody"))
        #expect(md.title == "The Title" && md.text.contains("body"))
        #expect(try read(s.write("c.swift", "func main() {}\n")).text == "func main() {}\n")
        #expect(try read(s.write("d.csv", "a,b\n1,2\n")).text.contains("1,2"))
        #expect(try read(s.write("e.json", #"{"k": "v"}"#)).text.contains("\"k\""))
    }

    @Test func htmlLosesTagsScriptsAndStylesAndKeepsItsTitle() throws {
        let s = try Scratch(); defer { s.clean() }
        let page = try read(s.write("p.html", "<html><head><title>My &amp; Page</title><style>p{}</style></head><body><script>var x=1;</script><h1>Hello</h1><p>Caf&#233; &lt;ok&gt;</p></body></html>"))
        #expect(page.text == "Hello\nCafé <ok>")
        #expect(page.title == "My & Page")
    }

    @Test func nonUTF8TextFallsBackToLatin1AndUTF16WithAMarkIsDecoded() throws {
        let s = try Scratch(); defer { s.clean() }
        #expect(try read(s.write("l.txt", data: Data([0x63, 0x61, 0x66, 0xE9]))).text == "café")
        let utf16 = Data([0xFF, 0xFE]) + (String("wide text").data(using: .utf16LittleEndian) ?? Data())
        #expect(try read(s.write("w.txt", data: utf16)).text.contains("wide text"))
    }

    @Test func aNulInTheFirst8KBMeansBinary() throws {
        let s = try Scratch(); defer { s.clean() }
        #expect(throws: ContentExtractor.Failure.skipped("not text")) { try read(s.write("bin.txt", data: Data("abc".utf8) + Data([0]) + Data("def".utf8))) }
        let late = try s.write("late.txt", data: Data(repeating: 0x61, count: 9000) + Data([0]) + Data("tail".utf8))
        #expect(try read(late).text.hasPrefix("aaaa"), "past the first 8 KB it is not looked at")
    }

    @Test func aLongFileIsCutAtTheLimitOnACharacterAndSaysSo() throws {
        let s = try Scratch(); defer { s.clean() }
        let big = try s.write("big.txt", String(repeating: "é", count: 5000))
        let cut = try read(big, limit: 1001)
        #expect(cut.truncated && cut.text.utf8.count <= 1001 && cut.text.allSatisfy { $0 == "é" })
        #expect(try !read(s.write("small.txt", "tiny")).truncated)
    }

    @Test func sizeCapsSkipHugeTextAndLargeCode() throws {
        let s = try Scratch(); defer { s.clean() }
        let text = s.url("huge.log")
        FileManager.default.createFile(atPath: text.path, contents: nil)
        let handle = try FileHandle(forWritingTo: text)
        try handle.truncate(atOffset: 9 << 20)
        try handle.close()
        #expect(throws: ContentExtractor.Failure.skipped("over 8 MB")) { try read(text) }
        let code = try s.write("gen.py", String(repeating: "x = 1\n", count: (1 << 20) / 6 + 10))
        #expect(throws: ContentExtractor.Failure.skipped("over 1 MB")) { try read(code) }
        #expect(try read(s.write("ok.py", String(repeating: "x = 1\n", count: 1000))).text.hasPrefix("x = 1"))
    }

    @Test func credentialsLockfilesAndMinifiedBundlesAreLeftOut() throws {
        let s = try Scratch(); defer { s.clean() }
        for name in [".env", ".env.local", "server.pem", "tls.key", "cert.p12", "id_rsa", "id_rsa.pub", "vault.kdbx", "login.keychain-db"] {
            #expect(ContentExtractor.skipReason(forName: name) == "credentials", "\(name)")
        }
        for name in ["package-lock.json", "Podfile.lock", "yarn.lock", "Package.resolved", "go.sum"] { #expect(ContentExtractor.skipReason(forName: name) == "lockfile", "\(name)") }
        #expect(ContentExtractor.skipReason(forName: "app.min.js") == "minified")
        #expect(ContentExtractor.skipReason(forName: "notes.txt") == nil && ContentExtractor.skipReason(forName: "environment.md") == nil)
        #expect(throws: ContentExtractor.Failure.skipped("credentials")) { try read(s.write("backup.txt", "x\n-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END RSA PRIVATE KEY-----\n")) }
        let bundle = try s.write("bundle.js", String(repeating: "a=1;", count: 2000) + "\n" + String(repeating: "b=2;", count: 2000))
        #expect(throws: ContentExtractor.Failure.skipped("minified")) { try read(bundle) }
        #expect(throws: ContentExtractor.Failure.skipped("lockfile")) { try read(s.write("Cargo.lock", "x")) }
    }

    @Test func credentialStyleNamesAreLeftOutWhateverTheirCase() {
        for name in ["credentials", "Credentials.json", "client_secret_123.apps.json", "secrets.yml", "SECRETS.yaml", "secrets.json", "db.secret", ".npmrc", ".pypirc", ".netrc",
                     ".git-credentials", "my-service-account-key.json", "dev.mobileprovision", "vpn.ovpn", "htpasswd", ".htpasswd", "auth.json", "token.json", "token_cache.json"] {
            #expect(ContentExtractor.skipReason(forName: name) == "credentials", "\(name)")
        }
        for name in ["credentials.md", "secrets.md", "tokens.txt", "token.swift", "service-account.md", "authors.json", "client.json"] { #expect(ContentExtractor.skipReason(forName: name) == nil, "\(name)") }
    }

    @Test func aKeyShapeInTheFirst8KBSkipsTheFileButAWordLikeSkDoesNot() throws {
        let s = try Scratch(); defer { s.clean() }
        let shapes = ["id = AKIAABCDEFGHIJKLMNOP", "token ghp_" + String(repeating: "a", count: 36), "github_pat_11ABC", "xoxb-1234-abcd", "key sk-" + String(repeating: "A", count: 24),
                      #"{"private_key" : "x"}"#, #"{ "private_key": "x" }"#]
        for (index, shape) in shapes.enumerated() {
            #expect(throws: ContentExtractor.Failure.skipped("credentials"), "\(shape)") { try read(s.write("notes\(index).txt", "intro\n\(shape)\n")) }
        }
        #expect(throws: ContentExtractor.Failure.skipped("credentials")) { try read(s.write("late.txt", String(repeating: "a", count: 9000) + "-----BEGIN PRIVATE KEY-----")) }
        #expect(try read(s.write("late-shape.txt", String(repeating: "a", count: 9000) + " AKIAABCDEFGHIJKLMNOP")).text.isEmpty == false)
        #expect(try read(s.write("risk.txt", "the risk-assessment-for-the-whole-program is due; AKIA is short; ghp_short")).text.isEmpty == false)
    }

    @Test func unreadableAndUnknownFilesFailOrSkipInsteadOfCrashing() throws {
        let s = try Scratch(); defer { s.clean() }
        #expect(throws: ContentExtractor.Failure.failed("not a readable file")) { try read(s.url("missing.txt")) }
        try FileManager.default.createDirectory(at: s.url("dir.txt"), withIntermediateDirectories: true)
        #expect(throws: ContentExtractor.Failure.failed("not a readable file")) { try read(s.url("dir.txt")) }
        #expect(throws: ContentExtractor.Failure.skipped("unsupported type")) { try read(s.write("a.bin", "x")) }
        #expect(throws: ContentExtractor.Failure.failed("not a zip file")) { try read(s.write("broken.docx", "not a zip")) }
        let link = s.url("link.txt")
        try s.write("real.txt", "x")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: s.url("real.txt"))
        #expect(throws: ContentExtractor.Failure.failed("not a readable file")) { try read(link) }
    }

    @Test func wordSheetsAndSlidesAreReadFromTheirXML() throws {
        let s = try Scratch(); defer { s.clean() }
        let docx = try read(s.zip("a.docx", [
            "word/document.xml": #"<w:document xmlns:w="w"><w:body><w:p><w:r><w:t>First paragraph</w:t></w:r></w:p><w:p><w:r><w:t>Second</w:t></w:r><w:r><w:tab/><w:t>part</w:t></w:r></w:p></w:body></w:document>"#,
        ]))
        #expect(docx.text == "First paragraph\nSecond part")

        let xlsx = try read(s.zip("b.xlsx", [
            "_rels/.rels": #"<Relationships><Relationship Id="r1" Type="x/officeDocument" Target="xl/workbook.xml"/></Relationships>"#,
            "xl/workbook.xml": #"<workbook xmlns:r="r"><sheets><sheet name="Budget" r:id="rId1"/></sheets></workbook>"#,
            "xl/_rels/workbook.xml.rels": #"<Relationships><Relationship Id="rId1" Type="x/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="x/sharedStrings" Target="sharedStrings.xml"/></Relationships>"#,
            "xl/sharedStrings.xml": #"<sst><si><t>Rent</t></si><si><t>Utilities</t></si></sst>"#,
            "xl/worksheets/sheet1.xml": #"<worksheet><sheetData><row><c t="s"><v>0</v></c><c><v>1200</v></c></row><row><c t="s"><v>1</v></c><c><v>90</v></c></row></sheetData></worksheet>"#,
        ]))
        #expect(xlsx.text.contains("Budget") && xlsx.text.contains("Rent\t1200") && xlsx.text.contains("Utilities\t90"))
        #expect(xlsx.locations.map(\.label) == ["Budget"] && xlsx.locations[0].offset == 0)

        let pptx = try read(s.zip("c.pptx", [
            "_rels/.rels": #"<Relationships><Relationship Id="r1" Type="x/officeDocument" Target="ppt/presentation.xml"/></Relationships>"#,
            "ppt/presentation.xml": #"<p:presentation xmlns:r="r"><p:sldIdLst><p:sldId r:id="rId1"/><p:sldId r:id="rId2"/></p:sldIdLst></p:presentation>"#,
            "ppt/_rels/presentation.xml.rels": #"<Relationships><Relationship Id="rId1" Type="x/slide" Target="slides/slide1.xml"/><Relationship Id="rId2" Type="x/slide" Target="slides/slide2.xml"/></Relationships>"#,
            "ppt/slides/slide1.xml": #"<p:sld><a:p><a:r><a:t>Quarterly roadmap</a:t></a:r></a:p></p:sld>"#,
            "ppt/slides/slide2.xml": #"<p:sld><a:p><a:r><a:t>Hiring plan</a:t></a:r></a:p></p:sld>"#,
        ]))
        #expect(pptx.text == "Quarterly roadmap\n\nHiring plan")
        #expect(pptx.locations.map(\.label) == ["s1", "s2"])
        let second = pptx.locations[1].offset
        #expect(String(decoding: Array(pptx.text.utf8)[second...], as: UTF8.self) == "Hiring plan")

        let ods = try read(s.zip("d.ods", ["content.xml": #"<office:document-content><table:table table:name="Sheet1"><table:table-row><table:table-cell><text:p>alpha</text:p></table:table-cell><table:table-cell><text:p>beta</text:p></table:table-cell></table:table-row></table:table></office:document-content>"#]))
        #expect(ods.text.contains("alpha\tbeta"))
    }

    @Test func aPasswordProtectedOfficeFileIsSkipped() throws {
        let s = try Scratch(); defer { s.clean() }
        let header = Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) + Data(repeating: 0, count: 100)
        #expect(throws: ContentExtractor.Failure.skipped("password-protected")) { try read(s.write("locked.docx", data: header)) }
    }

    @Test func rtfAndPDFAreReadWithPageLabels() throws {
        let s = try Scratch(); defer { s.clean() }
        let rtf = try read(s.write("n.rtf", #"{\rtf1\ansi\f0 Meeting notes about the harvest festival.}"#))
        #expect(rtf.text.contains("harvest festival"))
        let pdf = try read(s.pdf("p.pdf", pages: ["Alpha page about turbines", "Beta page about glaciers"]))
        #expect(pdf.locations.map(\.label) == ["p1", "p2"] && pdf.text.contains("turbines") && pdf.text.contains("glaciers") && !pdf.truncated)
        let second = Array(pdf.text.utf8)[pdf.locations[1].offset...]
        #expect(String(decoding: second, as: UTF8.self).hasPrefix("Beta"))
    }

    @Test func aLongPDFStopsAtEightyPages() throws {
        let s = try Scratch(); defer { s.clean() }
        let pdf = try read(s.pdf("long.pdf", pages: (1...85).map { "Page number \($0)" }))
        #expect(pdf.truncated && pdf.locations.count == ContentExtractor.maxPages && pdf.locations.last?.label == "p80")
    }

    // MARK: - The helper process

    private func extract(_ file: URL, helper: URL?, timeout: Duration = .seconds(10)) async throws -> ExtractedText {
        try await ContentExtractor.extract(file, helper: helper, timeout: timeout)
    }

    @Test func aPDFIsReadByTheHelperAndItsJSONIsDecoded() async throws {
        let s = try Scratch(); defer { s.clean() }
        let pdf = try s.pdf("p.pdf", pages: ["x"])
        let reply = #"{"text":{"text":"from the helper","locations":[{"label":"p1","offset":0}],"truncated":false}}"#
        let helper = try s.script("ok.sh", "echo '\(reply)'")
        let text = try await extract(pdf, helper: helper)
        #expect(text.text == "from the helper" && text.locations == [.init(label: "p1", offset: 0)])
    }

    @Test func theHelperIsGivenTheFileAndTheCapAndEverythingElseStaysInProcess() async throws {
        let s = try Scratch(); defer { s.clean() }
        let pdf = try s.pdf("p.pdf", pages: ["x"])
        let seen = s.url("argv.txt")
        let helper = try s.script("echo.sh", "echo \"$@\" > '\(seen.path)'; echo '{\"text\":{\"text\":\"t\",\"locations\":[],\"truncated\":false}}'")
        _ = try await extract(pdf, helper: helper)
        #expect(try String(contentsOf: seen, encoding: .utf8) == "extract \(pdf.path) --limit \(ContentExtractor.documentLimit)\n")
        let broken = try s.script("never.sh", "exit 9")
        #expect(try await extract(s.write("a.txt", "plain words"), helper: broken).text == "plain words", "text never needs the helper")
    }

    @Test func aHelperThatExits75WasKilledForMemoryAndOneThatHangsIsKilledAtTheTimeout() async throws {
        let s = try Scratch(); defer { s.clean() }
        let pdf = try s.pdf("p.pdf", pages: ["x"])
        await #expect(throws: ContentExtractor.Failure.failed("needed too much memory")) { try await extract(pdf, helper: s.script("big.sh", "exit 75")) }
        let began = ContinuousClock.now
        await #expect(throws: ContentExtractor.Failure.failed("took more than 1 seconds")) { try await extract(pdf, helper: s.script("hang.sh", "sleep 30"), timeout: .seconds(1)) }
        #expect(ContinuousClock.now - began < .seconds(10))
    }

    @Test func aHelperThatSaysSkippedOrFailedOrNothingUseful() async throws {
        let s = try Scratch(); defer { s.clean() }
        let pdf = try s.pdf("p.pdf", pages: ["x"])
        await #expect(throws: ContentExtractor.Failure.skipped("password-protected")) { try await extract(pdf, helper: s.script("a.sh", #"echo '{"error":"password-protected","skipped":true}'; exit 1"#)) }
        await #expect(throws: ContentExtractor.Failure.failed("can't open PDF")) { try await extract(pdf, helper: s.script("b.sh", #"echo '{"error":"can'"'"'t open PDF"}'; exit 1"#)) }
        await #expect(throws: ContentExtractor.Failure.failed("the helper stopped (3)")) { try await extract(pdf, helper: s.script("c.sh", "echo garbage; exit 3")) }
    }

    @Test func withoutAHelperPDFsAreUnavailableNotInvented() async throws {
        let s = try Scratch(); defer { s.clean() }
        let pdf = try s.pdf("p.pdf", pages: ["x"])
        await #expect(throws: ContentExtractor.Failure.unavailable("the rick helper is not bundled")) { try await extract(pdf, helper: nil) }
        #expect(try await ContentExtractor.extract(pdf, helper: nil, inProcess: true).text.contains("x"))
    }

    @Test func theHelperCommandPrintsOneJSONReplyForAFileAndForAFailure() throws {
        let s = try Scratch(); defer { s.clean() }
        let ok = ExtractHelper.run(path: try s.write("a.txt", "hello").path, limit: 1000)
        #expect(ok.succeeded && ok.json.hasSuffix("\n"))
        let reply = try JSONDecoder().decode(ExtractHelper.Reply.self, from: Data(ok.json.utf8))
        #expect(reply.text?.text == "hello")
        let skipped = try JSONDecoder().decode(ExtractHelper.Reply.self, from: Data(ExtractHelper.run(path: try s.write(".env", "K=1").path, limit: 1000).json.utf8))
        #expect(skipped.text == nil && skipped.skipped == true && skipped.error == "credentials")
        let failed = ExtractHelper.run(path: s.url("nope.txt").path, limit: 1000)
        #expect(!failed.succeeded && failed.json.contains("not a readable file"))
    }

    @Test func theWatchdogEndsTheProcessOnlyWhenMemoryHasGrownPastTheLimit() async throws {
        let fired = Mutex(0)
        let quiet = ExtractWatchdog(limit: 1 << 30, interval: 0.01) { fired.withLock { $0 += 1 } }
        quiet.start()
        try await Task.sleep(for: .milliseconds(150))
        quiet.stop()
        #expect(fired.withLock { $0 } == 0)

        let strict = ExtractWatchdog(limit: 8 << 20, interval: 0.01) { fired.withLock { $0 += 1 } }
        strict.start()
        var ballast = [UInt8](repeating: 1, count: 96 << 20)
        for i in stride(from: 0, to: ballast.count, by: 4096) { ballast[i] = UInt8(truncatingIfNeeded: i) }
        for _ in 0..<100 where fired.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        strict.stop()
        #expect(fired.withLock { $0 } >= 1 && ballast.count > 0)
        #expect(ExtractWatchdog.exitCode == 75)
    }
}
