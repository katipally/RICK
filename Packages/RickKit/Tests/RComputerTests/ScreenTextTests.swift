import ApplicationServices
import CoreGraphics
import Testing
@testable import RComputer

@Suite struct ScreenTextTests {
    private func read(_ window: FakeElement?, nodes: Int = 4000) -> ScreenText {
        let app = FakeElement("AXApplication")
        if let window { app.links[kAXFocusedWindowAttribute] = window }
        var budget = WalkBudget(seconds: 5, maxNodes: nodes)
        return ScreenTextReader.read(root: app, name: "Fixture", bundleID: "fixture.app", budget: &budget)
    }

    private func window(_ kids: [FakeElement], title: String = "Doc") -> FakeElement { FakeElement("AXWindow", title: title, kids) }

    @Test func onlyHttpAndHttpsPagesWithAHostAreAddresses() {
        #expect(ScreenTextReader.webURL(" https://example.com/a?b=1 ") == "https://example.com/a?b=1")
        #expect(ScreenTextReader.webURL("HTTP://Example.com") == "HTTP://Example.com")
        for raw in [nil, "", "file:///Users/me/a.txt", "about:blank", "chrome://settings", "chrome-extension://abc/page.html", "https://", "example.com", "javascript:alert(1)"] {
            #expect(ScreenTextReader.webURL(raw) == nil, "\(raw ?? "nil")")
        }
    }

    @Test func aWindowReadsTitleAndWholeValuesInDocumentOrder() {
        let body = String(repeating: "word ", count: 2000)
        let result = read(window([
            FakeElement("AXStaticText", value: "First"),
            FakeElement("AXGroup", title: "Container", [FakeElement("AXTextArea", value: body), FakeElement("AXButton", title: "Save")]),
            FakeElement("AXSlider", value: "0.5")
        ], title: "Notes"))
        #expect(result.windowTitle == "Notes" && result.appName == "Fixture" && result.bundleID == "fixture.app")
        #expect(result.text == "First\n\(body.trimmingCharacters(in: .whitespaces))\nSave")
        #expect(!result.truncated && result.url == nil)
    }

    @Test func secureAndPasswordLikeFieldsAreSkippedAndRepeatsCollapse() {
        let secure = FakeElement("AXTextField", value: "hunter2")
        secure.state.subrole = kAXSecureTextFieldSubrole
        let named = FakeElement("AXTextField", title: "Password", value: "swordfish")
        let result = read(window([secure, named, FakeElement("AXLink", title: "Docs", [FakeElement("AXStaticText", value: "Docs")]), FakeElement("AXStaticText", value: "  ")]))
        #expect(result.text == "Docs")
    }

    @Test func noWindowMeansNoTitleAndNoText() {
        let result = read(nil)
        #expect(result.windowTitle == nil && result.text.isEmpty && result.url == nil)
    }

    @Test func theAddressComesFromTheWebAreaElseTheDocument() {
        let area = FakeElement("AXWebArea", [FakeElement("AXStaticText", value: "Hello")])
        area.attributes[kAXURLAttribute] = "https://example.com/page"
        let browser = window([FakeElement("AXGroup", [area])], title: "Page")
        browser.attributes[kAXDocumentAttribute] = "https://other.example/"
        #expect(read(browser).url == "https://example.com/page")

        let nativeDoc = window([FakeElement("AXStaticText", value: "x")], title: "Report")
        nativeDoc.attributes[kAXDocumentAttribute] = "https://docs.example/report"
        #expect(read(nativeDoc).url == "https://docs.example/report")

        let localDoc = window([], title: "Report")
        localDoc.attributes[kAXDocumentAttribute] = "file:///Users/me/report.pdf"
        #expect(read(localDoc).url == nil)
    }

    @Test func aWebAreaWithoutAnHttpAddressFallsBackToTheDocument() {
        let area = FakeElement("AXWebArea")
        area.attributes[kAXURLAttribute] = "about:blank"
        let browser = window([area], title: "Tab")
        browser.attributes[kAXDocumentAttribute] = "https://example.com/"
        #expect(read(browser).url == "https://example.com/")
    }

    @Test func theNodeBudgetStopsTheWalkAndSaysSo() {
        let kids = (0..<50).map { FakeElement("AXStaticText", value: "line \($0)") }
        let result = read(window(kids), nodes: 10)
        #expect(result.truncated)
        #expect(result.text.split(separator: "\n").count == 9)
    }

    @Test func aHugeValueIsCutAtTheCharacterLimit() {
        let result = read(window([FakeElement("AXTextArea", value: String(repeating: "a", count: ScreenTextReader.maxCharacters * 2)), FakeElement("AXStaticText", value: "after")]))
        #expect(result.text.count == ScreenTextReader.maxCharacters)
    }

    @Test func theSensitiveCheckTakesTheUsersExtrasAndNameMarkers() {
        #expect(SensitiveApps.covers(bundleID: "com.1password.1password", name: "1Password", extra: []))
        #expect(SensitiveApps.covers(bundleID: "com.acme.Books", name: "Books", extra: ["com.acme.books"]))
        #expect(SensitiveApps.covers(bundleID: "com.x.y", name: "Coinbase", extra: []))
        #expect(!SensitiveApps.covers(bundleID: "com.acme.Books", name: "Books", extra: []))
    }

    @Test func settingsWindowsOnPrivacyPanesOrWithoutATitleAreHidden() {
        let settings = "com.apple.systempreferences"
        #expect(SensitiveApps.hidesWindow(bundleID: settings, title: "Privacy & Security"))
        #expect(SensitiveApps.hidesWindow(bundleID: settings, title: "Passwords"))
        #expect(SensitiveApps.hidesWindow(bundleID: settings, title: nil))
        #expect(!SensitiveApps.hidesWindow(bundleID: settings, title: "Displays"))
        #expect(!SensitiveApps.hidesWindow(bundleID: "com.apple.Notes", title: nil))
    }

    @Test func theChangedFractionCountsCellsThatMoved() {
        let flat = PixelSignature(cells: [UInt8](repeating: 100, count: 1024))
        var cells = [UInt8](repeating: 100, count: 1024)
        for index in 0..<64 { cells[index] = 160 }
        for index in 64..<128 { cells[index] = 103 }
        let moved = PixelSignature(cells: cells)
        #expect(flat.fractionChanged(from: flat) == 0)
        #expect(flat.fractionChanged(from: moved) == 64.0 / 1024.0)
        #expect(moved.fractionChanged(from: flat) == flat.fractionChanged(from: moved))
    }

    @Test func theBlackShareCountsOnlyNearBlackCells() {
        var cells = [UInt8](repeating: 30, count: 1024)
        for index in 0..<256 { cells[index] = 0 }
        for index in 256..<512 { cells[index] = 8 }
        let signature = PixelSignature(cells: cells)
        #expect(signature.share(atMost: 8) == 0.5)
        #expect(signature.share(atMost: 7) == 0.25)
        #expect(PixelSignature(cells: [UInt8](repeating: 30, count: 1024)).share(atMost: 8) == 0)
    }
}
