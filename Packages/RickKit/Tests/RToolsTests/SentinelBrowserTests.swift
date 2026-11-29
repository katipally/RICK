import Foundation
import Network
import Testing
@testable import RBrowser
@testable import RChat
import RHome
@testable import RTools

/// Loopback server that logs the Host header of every request it receives, so a test can prove a blocked navigation never left the browser.
private final class Hits: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    private var number: UInt16 = 0
    var list: [String] { lock.withLock { all } }
    var port: UInt16 { get { lock.withLock { number } } set { lock.withLock { number = newValue } } }
    func add(_ hit: String) { lock.withLock { all.append(hit) } }
}

private final class LoggingSite: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "rick.sentinel-site")
    private let hits = Hits()
    var port: UInt16 { hits.port }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [queue, hits] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let lines = request.split(separator: "\r\n")
                guard !lines.isEmpty else { connection.cancel(); return }
                let target = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let host = lines.first { $0.lowercased().hasPrefix("host:") }.map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) } ?? ""
                let path = String(target.split(separator: "?").first ?? "/")
                hits.add(String(host.split(separator: ":").first ?? "") + path)
                let port = hits.port
                var head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n", body = "<html><head><title>Page</title></head><body><p>\(path)</p></body></html>"
                if path == "/" {
                    body = """
                    <html><head><title>Start</title></head><body>
                    <a href="http://localhost:\(port)/secret">Other site</a>
                    <a href="/hop?to=/second">Same site redirect</a>
                    <a href="/hop?to=http://localhost:\(port)/redirected">Other site redirect</a>
                    <a href="http://localhost:\(port)/popup" target="_blank">Other site popup</a>
                    </body></html>
                    """
                } else if path == "/hop", let to = target.split(separator: "?").dropFirst().first?.dropFirst(3) {
                    head = "HTTP/1.1 302 Found\r\nLocation: \(to.removingPercentEncoding ?? String(to))\r\n"
                    body = ""
                }
                let response = head + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        hits.port = try await withCheckedThrowingContinuation { continuation in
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

    func url(_ path: String = "/", host: String = "127.0.0.1") -> URL { URL(string: "http://\(host):\(port)\(path)")! }
    var requests: [String] { hits.list }
    func stop() { listener.cancel() }
}

private func ref(_ lines: [String], containing text: String) throws -> String {
    let line = try #require(lines.first { $0.contains(text) }, "no line containing \(text)")
    return try #require(line.firstMatch(of: /\[(e\d+)\]/)).1.description
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_REAL_BROWSER_TESTS"] == "1"))
struct SentinelBrowserTests {
    private func makeBrowser(_ root: URL) -> ChromiumBrowser {
        ChromiumBrowser(root: root.appending(path: "browser"), wantsRealProfile: { false }, support: root.appending(path: "support"),
                        applications: BrowserLocator.defaultFolders, extraArguments: ["--headless=new"],
                        displays: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] }, idleLimit: .seconds(600))
    }

    /// Allows 127.0.0.1 only, like a policy with one allowed domain, and stops everything else.
    private static let judge: NavigationGuard.Judge = { host in host == "127.0.0.1" ? nil : "Stopped \(host)." }

    @Test func guardAllowsTheApprovedSiteAndStopsLinksRedirectsAndPopupsToAnother() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "rick-sentinel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let site = try await LoggingSite()
        defer { site.stop() }
        let browser = makeBrowser(root)
        defer { Task { await browser.close() } }

        try await NavigationJudge.$judge.withValue(Self.judge) {
            let opened = try await browser.open(site.url(), newTab: false)
            #expect(opened.title == "Start")

            // A same-site redirect lands.
            var page = try await browser.snapshot(fresh: true)
            let same = try await browser.click(try ref(page.lines, containing: "Same site redirect"))
            #expect(same.title == "Page" && same.url.hasSuffix("/second"))

            // A link to another host is stopped before the request leaves.
            _ = try await browser.open(site.url(), newTab: false)
            page = try await browser.snapshot(fresh: true)
            let stopped = try await browser.click(try ref(page.lines, containing: "Other site\""))
            #expect(stopped.notes.contains { $0.contains("A page navigation was stopped") })

            // A redirect from the approved site to another is stopped at the hop.
            _ = try await browser.open(site.url(), newTab: false)
            page = try await browser.snapshot(fresh: true)
            let hopped = try await browser.click(try ref(page.lines, containing: "Other site redirect"))
            #expect(!hopped.url.contains("redirected") && hopped.notes.contains { $0.contains("A page navigation was stopped") })

            // Opening the other host directly is stopped too, with the reason for the model.
            await #expect(throws: ChatError.self) { try await browser.open(site.url("/direct", host: "localhost"), newTab: false) }
        }
        #expect(!site.requests.contains { $0.hasPrefix("localhost/") })
    }

    @Test func aPopupToAnotherHostIsStoppedBeforeItsRequestLeaves() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "rick-sentinel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let site = try await LoggingSite()
        defer { site.stop() }
        let browser = makeBrowser(root)
        defer { Task { await browser.close() } }

        try await NavigationJudge.$judge.withValue(Self.judge) {
            _ = try await browser.open(site.url(), newTab: false)
            let page = try await browser.snapshot(fresh: true)
            _ = try? await browser.click(try ref(page.lines, containing: "Other site popup"))
            try await Task.sleep(for: .seconds(2))
        }
        #expect(!site.requests.contains { $0.hasPrefix("localhost/") })
    }

    @Test func aDoubleClickOrADragOntoALinkToAnotherHostIsStoppedBeforeItsRequestLeaves() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "rick-sentinel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let site = try await LoggingSite()
        defer { site.stop() }
        let browser = makeBrowser(root)
        defer { Task { await browser.close() } }

        try await NavigationJudge.$judge.withValue(Self.judge) {
            _ = try await browser.open(site.url(), newTab: false)
            let page = try await browser.snapshot(fresh: true)
            let doubled = try await browser.doubleClick(try ref(page.lines, containing: "Other site\""))
            #expect(doubled.notes.contains { $0.contains("A page navigation was stopped") })
            _ = try await browser.open(site.url(), newTab: false)
            let again = try await browser.snapshot(fresh: true)
            let dropped = try await browser.drag(try ref(again.lines, containing: "Same site redirect"), to: try ref(again.lines, containing: "Other site\""))
            #expect(dropped.url.hasPrefix("http://127.0.0.1"))
            try await Task.sleep(for: .seconds(1))
        }
        #expect(!site.requests.contains { $0.hasPrefix("localhost/") })
    }

    /// Uses the real internet: example.com and example.org are reserved test domains, and the first links to iana.org.
    @Test @MainActor func aBackgroundTaskReachesAnAllowedDomainAndIsStoppedAtANewOneByOpenAndByLink() async throws {
        let h = Harness([.allowOnce, .deny])
        defer { h.cleanUp() }
        try h.settings.update { $0.sentinelMode = .background; $0.sentinelAllow = ["example.com"] }
        let browser = makeBrowser(h.root)
        defer { Task { await browser.close() } }
        let tool = BrowseTool(gate: ToolGate(approver: h.approver, trace: h.trace, caller: "task"), browser: browser, paths: h.paths)

        let opened = try await tool.call(arguments: .init(action: .open, url: "https://example.com/")).text
        #expect(opened.contains("example.com"))

        let refused = try await tool.call(arguments: .init(action: .open, url: "https://example.org/")).text
        #expect(refused.contains("Declined"))

        let page = try await tool.call(arguments: .init(action: .read)).text
        let link = try ref(page.split(separator: "\n").map(String.init), containing: "iana.org")
        let clicked = try await tool.call(arguments: .init(action: .click, ref: link)).text
        #expect(clicked.contains("A page navigation was stopped") && clicked.contains("iana.org"))
        #expect(h.presenter.asked.filter { $0.tool == "sentinel" }.count == 1)
    }
}
