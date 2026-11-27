import CoreGraphics
import CoreText
import Foundation
import RCore
import RHome
import Testing
@testable import RPhone

struct AttachmentContentTests {
    private let window = RickLimits.Context.mentions(window: RickLimits.Context.defaultWindow)

    /// A fresh folder per test, with the files a person might pick.
    private struct Folder {
        let url = FileManager.default.temporaryDirectory.appending(path: "rick-attach-\(UUID().uuidString)")

        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

        func file(_ name: String, _ data: Data) throws -> PhoneAttachment {
            let target = url.appending(path: name)
            try data.write(to: target)
            return PhoneAttachment(kind: .file, name: name, url: target)
        }

        func file(_ name: String, _ text: String) throws -> PhoneAttachment { try file(name, Data(text.utf8)) }

        /// A zip made with the system `zip`, since the extractor only reads archives.
        func zip(_ name: String, _ entries: [String: String]) throws -> PhoneAttachment {
            let staging = url.appending(path: "stage-\(UUID().uuidString)")
            for (entry, text) in entries {
                let part = staging.appending(path: entry)
                try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: part)
            }
            let target = url.appending(path: name)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            process.arguments = ["-q", "-X", "-r", target.path, "."]
            process.currentDirectoryURL = staging
            try process.run()
            process.waitUntilExit()
            return PhoneAttachment(kind: .file, name: name, url: target)
        }

        func pdf(_ name: String, text: String, password: String? = nil) throws -> PhoneAttachment {
            let data = NSMutableData()
            var box = CGRect(x: 0, y: 0, width: 612, height: 792)
            let info = password.map { [kCGPDFContextUserPassword: $0, kCGPDFContextOwnerPassword: $0] as CFDictionary }
            let context = try #require(CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, info))
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 72, y: 700)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 18, nil)])), context)
            context.endPDFPage()
            context.closePDF()
            return try file(name, data as Data)
        }

        func clean() { try? FileManager.default.removeItem(at: url) }
    }

    @Test func aCredentialFileAndAKeyBlockAreNotSentToTheModel() async throws {
        let folder = try Folder(); defer { folder.clean() }
        let env = try await AttachmentContent.fileText(folder.file(".env", "API_KEY=sk-live-123456"), characters: window)
        #expect(env == "[Rick did not read this file: credentials]")
        let pem = "intro\n-----BEGIN RSA PRIVATE KEY-----\nMIIEsecretbody\n-----END RSA PRIVATE KEY-----\n"
        let notes = try await AttachmentContent.fileText(folder.file("notes.txt", pem), characters: window)
        #expect(notes == "[Rick did not read this file: credentials]" && !notes.contains("MIIE"))
        let bare = try folder.file("backup", pem)
        await #expect(throws: PhoneTurnError.unsupported("backup")) { try await AttachmentContent.fileText(bare, characters: window) }
    }

    @Test func wordAndExcelFilesAreReadAsText() async throws {
        let folder = try Folder(); defer { folder.clean() }
        let docx = try await AttachmentContent.fileText(folder.zip("a.docx", ["word/document.xml": #"<w:document xmlns:w="w"><w:body><w:p><w:r><w:t>Quarterly letter</w:t></w:r></w:p></w:body></w:document>"#]), characters: window)
        #expect(docx == "Quarterly letter")
        let xlsx = try await AttachmentContent.fileText(folder.zip("b.xlsx", [
            "_rels/.rels": #"<Relationships><Relationship Id="r1" Type="x/officeDocument" Target="xl/workbook.xml"/></Relationships>"#,
            "xl/workbook.xml": #"<workbook xmlns:r="r"><sheets><sheet name="Budget" r:id="rId1"/></sheets></workbook>"#,
            "xl/_rels/workbook.xml.rels": #"<Relationships><Relationship Id="rId1" Type="x/worksheet" Target="worksheets/sheet1.xml"/></Relationships>"#,
            "xl/worksheets/sheet1.xml": #"<worksheet><sheetData><row><c><v>1200</v></c></row></sheetData></worksheet>"#,
        ]), characters: window)
        #expect(xlsx.contains("Budget") && xlsx.contains("1200"))
    }

    @Test func aFileWithAnUnknownExtensionIsReadWhenItIsText() async throws {
        let folder = try Folder(); defer { folder.clean() }
        #expect(try await AttachmentContent.fileText(folder.file("notes.weird", "plain words"), characters: window) == "plain words")
    }

    @Test func aBinaryFileIsRefusedWithTheMessageNamingWhatIsSupported() async throws {
        let folder = try Folder(); defer { folder.clean() }
        let song = try folder.file("song.mp3", Data([0x49, 0x44, 0x33, 0x00]) + Data(repeating: 0x01, count: 64))
        await #expect(throws: PhoneTurnError.unsupported("song.mp3")) { try await AttachmentContent.fileText(song, characters: window) }
        #expect(PhoneTurnError.unsupported("song.mp3").errorDescription?.contains("Office documents") == true)
    }

    @Test func aLongFileIsCutToTheWindowShareWithTheFooter() async throws {
        let folder = try Folder(); defer { folder.clean() }
        let long = try folder.file("long.txt", String(repeating: "a", count: window + 500))
        let text = try await AttachmentContent.fileText(long, characters: window)
        #expect(text.hasSuffix("\n\n[truncated: first \(window) of \(window + 500) characters]"))
        #expect(text.count == window + "\n\n[truncated: first \(window) of \(window + 500) characters]".count)
        let small = try await AttachmentContent.fileText(folder.file("small.txt", String(repeating: "a", count: window + 500)), characters: 100)
        #expect(small.hasSuffix("characters]") && small.hasPrefix(String(repeating: "a", count: 100) + "\n\n"))
    }

    @Test func aLockedPDFIsSkippedAndAReadablePDFIsRead() async throws {
        let folder = try Folder(); defer { folder.clean() }
        let locked = try await AttachmentContent.fileText(folder.pdf("locked.pdf", text: "secret words", password: "pw"), characters: window)
        #expect(locked == "[Rick did not read this file: password-protected]")
        #expect(try await AttachmentContent.fileText(folder.pdf("open.pdf", text: "Alpha page about turbines"), characters: window).contains("turbines"))
    }

    @Test func aFileThatCannotBeReadKeepsItsNameInTheStoredBlock() async throws {
        let folder = try Folder(); defer { folder.clean() }
        let blocks = try await AttachmentContent.blocks(text: "", attachments: [folder.file("legacy.doc", "x")], characters: window)
        guard case .text(let block) = try #require(blocks.first), let attached = AttachedFile.split(block) else { Issue.record("not an attached file block"); return }
        #expect(attached.name == "legacy.doc" && attached.text.hasPrefix("[Rick did not read this file:"))
    }
}
