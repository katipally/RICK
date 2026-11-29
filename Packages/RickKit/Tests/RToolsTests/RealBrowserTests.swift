import Darwin
import Foundation
import ImageIO
import Network
import Testing
@testable import RChat
import RHome
@testable import RTools
@testable import RBrowser

/// Serves a few fixed pages on 127.0.0.1 so the browser has something real to load.
private final class TestSite: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "rick.test-site")
    private(set) var port: UInt16 = 0

    static let pages: [String: String] = [
        "/": """
        <html><head><title>Rick Test</title></head><body>
        <h1>Hello Rick</h1><p>Welcome text.</p>
        <label for="q">Search</label><input id="q" name="q">
        <button type="button" onclick="document.getElementById('out').textContent='You typed: '+document.getElementById('q').value">Go</button>
        <button type="button" onclick="alert('boo'); document.getElementById('out').textContent='after alert'">Alert</button>
        <div id="out">nothing yet</div>
        <select id="color" aria-label="Color"><option value="r">Red</option><option value="b">Blue</option></select>
        <a href="/second?token=SECRET">Second page</a> <a href="/item?id=42">Item page</a> <a href="/login">Login page</a> <a href="/popup" target="_blank">Popup link</a>
        <a href="http://nonexistent.invalid/">Broken</a>
        <form action="/second" method="get"><input name="n"><button type="submit">Send form</button></form>
        </body></html>
        """,
        "/tricks": """
        <html><head><title>Tricks</title></head><body>
        <p>Plain visible text.</p>
        <p style="opacity:0">Invisible opacity text.</p>
        <p style="visibility:hidden">Invisible visibility text.</p>
        <p style="position:absolute;left:-9999px">Invisible offscreen text.</p>
        <p style="overflow:hidden;width:1px;height:1px">Invisible clipped text.</p>
        <p style="font-size:0">Invisible zero size text.</p>
        <button aria-label="Next">Buy now</button>
        <input name="user_pin" value="1234">
        <input name="shipping" value="home delivery">
        <input id="spin" placeholder="Spin count" value="seven">
        <input placeholder="Enter your PIN" value="9876">
        <input name="newpassword" value="hunter2">
        <input id="pw" type="password" value="topsecret"><button type="button" onclick="document.getElementById('pw').type='text'">Show</button>
        </body></html>
        """,
        "/play": """
        <html><head><title>Play</title></head><body>
        <button onmouseover="out.textContent='hovered'">Hover me</button>
        <button oncontextmenu="out.textContent='right clicked'; return false">Right</button>
        <button ondblclick="out.textContent='double clicked'">Double</button>
        <div role="button" draggable="true" ondragstart="event.dataTransfer.setData('text','x')" style="width:80px;height:40px;background:#ccc">Native source</div>
        <div role="button" ondragover="event.preventDefault()" ondrop="out.textContent='native dropped'" style="width:80px;height:40px;background:#aaf">Native target</div>
        <div role="button" onmousedown="window.armed = true" style="width:80px;height:40px;background:#cfc">Mouse source</div>
        <div role="button" onmouseup="if (window.armed) out.textContent='mouse dropped'" style="width:80px;height:40px;background:#fcc">Mouse target</div>
        <input type="file" aria-label="Resume" onchange="out.textContent='file ' + this.files[0].name">
        <button onclick="out.textContent = confirm('Sure?') ? 'said yes' : 'said no'">Ask</button>
        <button onclick="out.textContent = 'got ' + prompt('Name?', 'x')">Prompt</button>
        <button onclick="confirm('Again?'); out.textContent='ran on'">Ignore</button>
        <div id="out">nothing</div>
        </body></html>
        """,
        "/second": "<html><head><title>Second</title></head><body><p>Second page body</p></body></html>",
        "/popup": "<html><head><title>Popup</title></head><body><p>Popup body</p></body></html>",
        "/login": "<html><head><title>Login</title></head><body><input type=\"password\" aria-label=\"Password\"><button>Go</button></body></html>",
        "/big": "<html><head><title>Big</title></head><body>" + (1...5_000).map { "<p>Paragraph \($0) " + String(repeating: "lorem ", count: 30) + "</p>" }.joined() + "</body></html>"
    ]

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let path = request.split(separator: " ").dropFirst().first.map { String($0.split(separator: "?")[0]) } ?? "/"
                if path == "/hang" { return }
                let body = Self.pages[path]
                let head = "HTTP/1.1 \(body == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \((body ?? "").utf8.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data((head + (body ?? "")).utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        port = try await withCheckedThrowingContinuation { continuation in
            let done = NSLock()
            nonisolated(unsafe) var resumed = false
            listener.stateUpdateHandler = { [listener] state in
                done.lock(); defer { done.unlock() }
                guard !resumed else { return }
                switch state {
                case .ready: resumed = true; continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): resumed = true; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func url(_ path: String = "/") -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
    func stop() { listener.cancel() }
}

private func ref(_ lines: [String], containing text: String) throws -> String {
    let line = try #require(lines.first { $0.contains(text) }, "no line containing \(text)")
    return try #require(line.firstMatch(of: /\[(e\d+)\]/)).1.description
}

/// Drives a real installed Chromium-family browser on a temporary clean profile against a local page.
/// Run with RICK_REAL_BROWSER_TESTS=1. It never touches the user's own browser profile.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_REAL_BROWSER_TESTS"] == "1"))
struct RealBrowserTests {
    private func makeBrowser(_ root: URL) -> ChromiumBrowser {
        ChromiumBrowser(root: root.appending(path: "browser"), wantsRealProfile: { false }, support: root.appending(path: "support"),
                        applications: BrowserLocator.defaultFolders, extraArguments: ["--headless=new"],
                        displays: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] }, idleLimit: .seconds(600))
    }

    @Test func navigatesReadsClicksTypesSelectsAndCloses() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "rick-real-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let site = try await TestSite()
        defer { site.stop() }
        let install = try #require(BrowserLocator.find(), "no supported browser installed")
        print("REAL BROWSER:", install.name, install.executable.path)
        let browser = makeBrowser(root)

        // Reading before anything is open fails cleanly.
        await #expect(throws: ChatError.self) { try await browser.snapshot(fresh: true) }

        let opened = try await browser.open(site.url(), newTab: false)
        #expect(opened.title == "Rick Test" && opened.tab == "t1" && opened.url == site.url().absoluteString)
        let pid = try #require(await browser.processID)

        let page = try await browser.snapshot(fresh: true)
        #expect(page.handoff == nil && !page.cut)
        #expect(page.lines.first == "# Hello Rick" && page.lines.contains("Welcome text."))
        #expect(page.lines.contains { $0.contains("link \"Second page\" -> ") && !$0.contains("SECRET") && $0.hasSuffix("/second?token=...") })
        #expect(page.lines.contains { $0.contains("link \"Item page\" -> ") && $0.hasSuffix("/item?id=42") })
        let input = try ref(page.lines, containing: "input:text \"Search\"")
        let go = try ref(page.lines, containing: "button \"Go\"")

        let element = try await browser.element(input)
        #expect(element.tag == "input" && !element.secret && element.handoff == nil && element.host == "127.0.0.1:\(site.port)")

        _ = try await browser.type(input, text: "rick rules", submit: false)
        _ = try await browser.click(go)
        let after = try await browser.snapshot(fresh: true)
        #expect(after.lines.contains("You typed: rick rules"))
        #expect(after.lines.contains { $0.contains("value=\"rick rules\"") })

        let color = try ref(after.lines, containing: "select \"Color\"")
        #expect(after.lines.contains { $0.contains("options: Red | Blue") })
        _ = try await browser.select(color, option: "blue")
        #expect(try await browser.snapshot(fresh: true).lines.contains { $0.contains("select \"Color\" = \"Blue\"") })
        await #expect(throws: ChatError.self) { try await browser.select(color, option: "Purple") }

        // A page dialog does not hang the page.
        let alertButton = try ref(after.lines, containing: "button \"Alert\"")
        let alerted = try await browser.click(alertButton)
        #expect(alerted.notes.contains { $0.contains("A page dialog was closed: alert \"boo\"") })
        #expect(try await browser.snapshot(fresh: true).lines.contains("after alert"))

        // Links navigate, and stale refs are refused.
        let fresh = try await browser.snapshot(fresh: true)
        let second = try ref(fresh.lines, containing: "link \"Second page\"")
        let landed = try await browser.click(second)
        #expect(landed.title == "Second" && landed.url.hasSuffix("/second?..."))
        await #expect(throws: ChatError.self) { try await browser.click(second) }
        #expect(try await browser.snapshot(fresh: true).lines == ["Second page body"])

        // Forms are submit clicks.
        _ = try await browser.open(site.url(), newTab: false)
        let forms = try await browser.snapshot(fresh: true)
        let send = try await browser.element(try ref(forms.lines, containing: "button \"Send form\""))
        #expect(send.submit && BrowseRisk.isRisky(send))

        // A target=_blank link opens a tab that Rick follows; tabs list and switch work.
        let popup = try await browser.click(try ref(forms.lines, containing: "Popup link"))
        #expect(popup.title == "Popup" && popup.tab == "t2" && popup.notes.contains { $0.contains("new tab opened") })
        let tabs = try await browser.tabs()
        #expect(tabs.map(\.id) == ["t1", "t2"] && tabs.first { $0.current }?.id == "t2")
        let back = try await browser.switchTab("t1")
        #expect(back.title == "Rick Test")
        try await browser.closeTab("t2")
        #expect(try await browser.tabs().map(\.id) == ["t1"])

        // A password page is reported for hand-over, and its field is marked secret.
        let login = try await browser.open(site.url("/login"), newTab: false)
        #expect(login.title == "Login")
        let loginPage = try await browser.snapshot(fresh: true)
        #expect(loginPage.handoff == "password")
        #expect(loginPage.lines.contains { $0.contains("[secret: the user types this]") })

        // Errors read well.
        await #expect(throws: ChatError.self) { try await browser.open(URL(string: "http://nonexistent.invalid/")!, newTab: false) }
        do { _ = try await browser.open(URL(string: "http://nonexistent.invalid/")!, newTab: false) }
        catch { #expect(error.localizedDescription.contains("could not be found")) }
        await #expect(throws: ChatError.self) { try await browser.open(URL(string: "http://127.0.0.1:1/")!, newTab: false) }

        // A huge page is cut by the page itself and then paged by the tool.
        _ = try await browser.open(site.url("/big"), newTab: false)
        let big = try await browser.snapshot(fresh: true)
        #expect(big.cut && big.lines.count <= 2_000)

        // Closing every tab leaves a browser that can open again.
        for tab in try await browser.tabs() { try await browser.closeTab(tab.id) }
        await #expect(throws: ChatError.self) { try await browser.snapshot(fresh: true) }
        let reopened = try await browser.open(site.url("/second"), newTab: false)
        #expect(reopened.title == "Second")

        // A crashed browser is replaced, and the model is told.
        kill(pid, SIGKILL)
        try await Task.sleep(for: .milliseconds(500))
        await #expect(throws: ChatError.self) { try await browser.snapshot(fresh: true) }
        let restarted = try await browser.open(site.url(), newTab: false)
        #expect(restarted.notes.contains { $0.contains("closed or crashed") })

        // Closing ends the browser Rick started.
        let newPID = try #require(await browser.processID)
        #expect(newPID != pid)
        await browser.close()
        #expect(kill(newPID, 0) != 0)
        #expect(await browser.processID == nil)
        await browser.close()
    }

    @Test func refsKeepTheirNumberAcrossReadsAndDieWithTheirElement() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "rick-real-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let site = try await TestSite()
        defer { site.stop() }
        let browser = makeBrowser(root)
        _ = try await browser.open(site.url(), newTab: false)
        let first = try await browser.snapshot(fresh: true)
        let input = try ref(first.lines, containing: "input:text \"Search\""), go = try ref(first.lines, containing: "button \"Go\"")
        _ = try await browser.type(input, text: "kept", submit: false)
        let again = try await browser.snapshot(fresh: true)
        #expect(try ref(again.lines, containing: "button \"Go\"") == go)
        #expect(again.lines.contains { $0.hasPrefix("[\(input)] input:text") && $0.contains("kept") })
        #expect(RefLines.parse(first.lines).keys == RefLines.parse(again.lines).keys)
        _ = try await browser.click(try ref(again.lines, containing: "link \"Second page\""))
        await #expect(throws: ChatError.self) { try await browser.element(input) }
        await browser.close()
    }

    @Test func pageScriptSeesWhatAPersonSeesAndHidesSecretValues() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "rick-real-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let site = try await TestSite()
        defer { site.stop() }
        let browser = makeBrowser(root)
        _ = try await browser.open(site.url("/tricks"), newTab: false)
        let pid = try #require(await browser.processID)
        var page = try await browser.snapshot(fresh: true)
        #expect(page.lines.contains("Plain visible text."))
        #expect(!page.lines.contains { $0.contains("Invisible") })

        let next = try ref(page.lines, containing: "button \"Next\"")
        let element = try await browser.element(next)
        #expect(element.label == "Next" && element.text == "Buy now" && BrowseRisk.isRisky(element))

        let secrets = page.lines.filter { $0.contains("input:") }
        #expect(secrets.filter { $0.contains("[secret: the user types this]") }.count == 4)
        #expect(!secrets.contains { $0.contains("1234") || $0.contains("9876") || $0.contains("hunter2") })
        #expect(secrets.contains { $0.contains("\"shipping\"") && $0.contains("value=\"home delivery\"") })
        #expect(secrets.contains { $0.contains("Spin count") && $0.contains("value=\"seven\"") })

        _ = try await browser.click(try ref(page.lines, containing: "button \"Show\""))
        page = try await browser.snapshot(fresh: true)
        #expect(!page.lines.contains { $0.contains("topsecret") })

        await browser.close()
        #expect(kill(pid, 0) != 0 && kill(-pid, 0) != 0)
    }

    @Test func slowSiteGivesBackControl() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "rick-real-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let site = try await TestSite()
        defer { site.stop() }
        let browser = makeBrowser(root)
        let started = ContinuousClock.now
        do {
            let state = try await browser.open(site.url("/hang"), newTab: false)
            #expect(state.notes.contains { $0.contains("still loading") })
        } catch {
            #expect(error.localizedDescription.contains("did not answer"))
        }
        #expect(ContinuousClock.now - started < .seconds(45))
        let state = try await browser.open(site.url("/second"), newTab: false)
        #expect(state.title == "Second")
        await browser.close()
    }

    @Test func ownWindowActionsHoverClickDragUploadAnswerDialogsAndCapture() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "rick-real-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let site = try await TestSite()
        defer { site.stop() }
        let browser = makeBrowser(root)
        defer { Task { await browser.close() } }
        let upload = root.appending(path: "notes.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: upload)

        _ = try await browser.open(site.url("/play"), newTab: false)
        func lines() async throws -> [String] { try await browser.snapshot(fresh: true).lines }
        func said() async throws -> String { try await lines().last ?? "" }
        let page = try await lines()

        _ = try await browser.hover(try ref(page, containing: "button \"Hover me\""))
        #expect(try await said() == "hovered")
        _ = try await browser.rightClick(try ref(page, containing: "button \"Right\""))
        #expect(try await said() == "right clicked")
        _ = try await browser.doubleClick(try ref(page, containing: "button \"Double\""))
        #expect(try await said() == "double clicked")

        _ = try await browser.drag(try ref(page, containing: "Native source"), to: try ref(page, containing: "Native target"))
        #expect(try await said() == "native dropped")
        _ = try await browser.drag(try ref(page, containing: "Mouse source"), to: try ref(page, containing: "Mouse target"))
        #expect(try await said() == "mouse dropped")

        let visible = try ref(page, containing: "input:file \"Resume\"")
        let info = try await browser.element(visible)
        #expect(info.tag == "input" && info.type == "file")
        _ = try await browser.upload(visible, file: upload)
        #expect(try await said() == "file notes.txt")
        await #expect(throws: ChatError.self) { try await browser.upload(try ref(page, containing: "button \"Hover me\""), file: upload) }

        let ask = try ref(page, containing: "button \"Ask\""), prompt = try ref(page, containing: "button \"Prompt\"")
        let asked = try await browser.click(ask)
        #expect(asked.notes.contains { $0.contains("A confirm dialog is open: \"Sure?\"") })
        let waiting = try #require(await browser.pendingDialog())
        #expect(waiting.kind == "confirm" && waiting.message == "Sure?" && waiting.host == "127.0.0.1:\(site.port)")
        await #expect(throws: ChatError.self) { try await browser.snapshot(fresh: true) }
        _ = try await browser.answerDialog(accept: true, text: nil)
        #expect(try await said() == "said yes")
        #expect(await browser.pendingDialog() == nil)
        await #expect(throws: ChatError.self) { try await browser.answerDialog(accept: true, text: nil) }

        _ = try await browser.click(ask)
        _ = try await browser.answerDialog(accept: false, text: nil)
        #expect(try await said() == "said no")
        _ = try await browser.click(prompt)
        #expect(await browser.pendingDialog()?.kind == "prompt")
        _ = try await browser.answerDialog(accept: true, text: "Rick")
        #expect(try await said() == "got Rick")

        // A dialog nobody answers is declined by the next action, and the page runs on.
        _ = try await browser.click(try ref(page, containing: "button \"Ignore\""))
        #expect(await browser.pendingDialog() != nil)
        _ = try await browser.answerDialog(accept: false, text: nil)
        #expect(try await said() == "ran on")

        let png = try await browser.screenshot()
        #expect(png.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        let image = try #require(CGImageSourceCreateWithData(png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.width > 0 && image.height > 0)
    }
}
