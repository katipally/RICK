import Foundation
import ImageIO
import RChat
import RHome
import RToolsCore
import UniformTypeIdentifiers
import WebKit
#if canImport(UIKit)
import UIKit
private typealias PlatformImage = UIImage
#else
import AppKit
private typealias PlatformImage = NSImage
#endif

/// Rick's own browser on WebKit, for macOS and iOS: tabs are web views sharing one persistent profile, and the model sees them exactly as it sees Chromium.
/// Everything runs on the main actor. Snapshot, refs and notes follow `BrowserDriving`; input is synthetic (see `WebKitScript`), never native events.
/// Pausing hands the view to the user: every call but `close` then throws `WebKitError.paused` until `resume`.
@MainActor
public final class WebKitBrowser: BrowserDriving {
    public typealias Judge = @Sendable (String) async -> String?

    static let loadLimit = Duration.seconds(15)
    /// A hard cap on any single page script, so a hung page can never hold a tool call.
    static let callLimit = Duration.seconds(20)
    /// Frames beyond this many per page are not read. Refs of frame N are offset by N * `slotSize`.
    static let frameSlots = 8
    static let slotSize = 10_000
    static let uploadLimit = 10_000_000
    private static let world = WKContentWorld.world(name: "rick-agent")
    private static let stale = ChatError.invalidRequest("That ref is out of date. Read the page again for fresh refs.")
    private static let covered = ChatError.invalidRequest("Something else covers that element, or it is off screen. Scroll to it or close what covers it, then try again.")
    private static let crashedPage = ChatError.invalidRequest("The page crashed. Use open to load it again.")
    private static let dialogOpen = ChatError.invalidRequest("The page is waiting on a dialog. Use dialog to answer it.")
    private static let noSecrets = ChatError.invalidRequest("Rick never types passwords, card numbers, codes or keys. Ask the user to type this in the browser window.")
    private static let freshLook = ChatError.invalidRequest("The person had the page. Read it again before acting.")
    /// How long after Rick's last page call or load the browser still counts as busy, so a card polls a little past the last change.
    private static let busyWindow = Duration.seconds(3)

    /// What a SwiftUI host shows and observes: the current view, the agent's pointer, the takeover state.
    public let presence = WebKitPresence()
    /// Read for each new tab and navigation; changing `desktopMode` or `userAgent` takes effect on the next one.
    public var options: WebKitOptions
    var judge: Judge?
    private let judgeProvider: @Sendable () -> Judge?
    private let store: WKWebsiteDataStore
    private let cookies: CookieBackup?
    private let hook = FrameHook()
    private var pages: [Int: WebKitTab] = [:] { didSet { presence.tabCount = pages.count } }
    private var current: Int? { didSet { presence.webView = current.flatMap { pages[$0] }?.webView; presence.cursor = nil } }
    private var nextID = 1
    private var notes: [String] = []
    private var sweeper: Task<Void, Never>?
    private var pressure: Any?
    private var restoring: Task<Void, Never>?
    private var cookiesRestored = false
    private var saving: Task<Void, Never>?
    /// Set by `giveBack` and cleared by the next page read.
    private var needsFreshLook = false
    private var lastActive: ContinuousClock.Instant?

    /// `judge` is read at the start of every call and answers a host with nil to let a navigation go there, else the reason to stop it. Pass `{ NavigationJudge.judge }` so the tool's per-turn judge applies.
    public init(options: WebKitOptions = WebKitOptions(), judge: @escaping @Sendable () -> Judge? = { nil }) {
        self.options = options
        judgeProvider = judge
        store = options.isPrivate ? .nonPersistent() : WKWebsiteDataStore(forIdentifier: WebKitOptions.profileID)
        cookies = options.isPrivate ? nil : options.cookieBackup.map { CookieBackup(file: $0) }
        hook.browser = self
    }

    // MARK: Takeover

    /// Stops the model from acting, so the user can use the current tab's view (`presence.webView`).
    public func pause(for reason: WebKitPause = .user) { presence.pausedBy = reason }

    /// Runs when a page starts needing the user's own hands (sign-in, payment, passkey). The browser is already held then, so the host can bring up its view.
    public var onHandoff: (@MainActor (String) -> Void)?

    private func noteHandoff(_ kind: String?) {
        presence.handoff = kind
        guard let kind, !presence.isPaused else { return }
        pause()
        onHandoff?(kind)
    }

    private func requireRunning() throws { if let reason = presence.pausedBy { throw WebKitError.paused(reason) } }

    /// Before any step that acts on the page: refs read before the person had it may now point at anything.
    private func requireFreshLook() throws {
        try requireRunning()
        if needsFreshLook { throw Self.freshLook }
    }

    /// Gives the page back to the model. The user may have changed anything, so every snapshot is discarded.
    public func resume() {
        presence.pausedBy = nil
        presence.handoff = nil
        for tab in pages.values { tab.invalidate() }
    }

    // MARK: Session

    private func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        if options.userAgent == nil {
            #if os(iOS)
            let engine = "Safari/604.1"
            #else
            let engine = "Safari/605.1.15"
            #endif
            configuration.applicationNameForUserAgent = "Version/\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion).0 \(engine)"
        }
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(source: WebKitScript.install, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.world))
        controller.addUserScript(WKUserScript(source: WebKitScript.hello, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.world))
        controller.add(hook, contentWorld: Self.world, name: "rickFrame")
        return configuration
    }

    /// A tab for `configuration`, which a page-opened window must use as WebKit gives it. Makes room first: O(tabs).
    private func addTab(configuration given: WKWebViewConfiguration? = nil) throws -> WebKitTab {
        while pages.count >= max(options.maxTabs, 1) {
            guard let oldest = pages.values.filter({ $0.id != current && $0.held == nil }).min(by: { $0.lastUsed < $1.lastUsed }) else {
                throw ChatError.invalidRequest("Too many tabs are open. Use closeTab first.")
            }
            evict(oldest, because: "the tab limit")
        }
        let web = WKWebView(frame: CGRect(origin: .zero, size: options.viewport), configuration: given ?? configuration())
        web.customUserAgent = options.userAgent
        let tab = WebKitTab(id: nextID, webView: web, owner: self)
        nextID += 1
        pages[tab.id] = tab
        startWatching()
        return tab
    }

    func popup(configuration: WKWebViewConfiguration) -> WKWebView? {
        guard let tab = try? addTab(configuration: configuration) else { return nil }
        current = tab.id
        return tab.webView
    }

    func pageClosed(_ tab: WebKitTab) {
        guard pages[tab.id] != nil else { return }
        tab.shutdown()
        pages[tab.id] = nil
        if current == tab.id { current = nil }
    }

    func pageFinished() {
        guard cookies != nil, cookiesRestored else { return }
        saving?.cancel()
        saving = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { await saveCookies() }
        }
    }

    /// A web content process that died is reloaded, unless it keeps dying: then the tab is left for `open` to load again.
    func processDied(_ tab: WebKitTab) {
        tab.invalidate()
        let now = ContinuousClock.now
        tab.crashes = tab.crashes.filter { now - $0 < WebKitTab.crashWindow } + [now]
        guard tab.crashes.count <= WebKitTab.crashLimit, let url = tab.lastURL ?? tab.webView.url else { tab.crashed = true; tab.settled = true; return }
        tab.settled = false
        tab.notes.append("The page crashed and was reloaded.")
        tab.webView.load(URLRequest(url: url))
    }

    /// A free file name inside the downloads folder, never outside it, or nil when downloads are off. O(existing files with the same name).
    func downloadDestination(for suggested: String) -> URL? {
        guard let folder = options.downloads else { return nil }
        let clean = (suggested as NSString).lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let name = clean.isEmpty ? "download" : clean
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var candidate = folder.appending(path: name), count = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            count += 1
            candidate = folder.appending(path: ext.isEmpty ? "\(base) \(count)" : "\(base) \(count).\(ext)")
        }
        return candidate
    }

    private func evict(_ tab: WebKitTab, because reason: String) {
        tab.shutdown()
        pages[tab.id] = nil
        notes.append("Closed tab \(tab.label) to stay within \(reason).")
    }

    /// Closes tabs other than the current one that nobody has used for `idleTabLimit`.
    private func evictIdle() {
        let cutoff = ContinuousClock.now - options.idleTabLimit
        for tab in pages.values where tab.id != current && tab.held == nil && tab.lastUsed < cutoff { evict(tab, because: "memory, as it sat idle") }
    }

    /// Closes every tab but the current one.
    private func relieve() {
        for tab in pages.values where tab.id != current && tab.held == nil { evict(tab, because: "memory, as the system asked") }
    }

    private func startWatching() {
        guard sweeper == nil else { return }
        sweeper = Task { [weak self] in
            while !Task.isCancelled, let limit = self?.options.idleTabLimit {
                try? await Task.sleep(for: max(limit / 4, .seconds(1)))
                self?.evictIdle()
            }
        }
        #if canImport(UIKit)
        pressure = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.relieve() }
        }
        #else
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in Task { @MainActor in self?.relieve() } }
        source.resume()
        pressure = source
        #endif
    }

    private func stopWatching() {
        sweeper?.cancel(); sweeper = nil
        #if canImport(UIKit)
        if let token = pressure as? NSObjectProtocol { NotificationCenter.default.removeObserver(token) }
        #else
        (pressure as? DispatchSourceMemoryPressure)?.cancel()
        #endif
        pressure = nil
    }

    func frameAppeared(_ message: WKScriptMessage) {
        guard !message.frameInfo.isMainFrame, let web = message.webView, let tab = pages.values.first(where: { $0.webView === web }) else { return }
        tab.register(message.frameInfo)
    }

    // MARK: Cookie backup

    private func liveCookies() async -> [CookieBackup.Entry] {
        await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { continuation.resume(returning: $0.map(CookieBackup.Entry.init)) }
        }
    }

    private func restoreCookiesOnce() async {
        guard let cookies, !cookiesRestored else { return }
        if restoring == nil {
            restoring = Task {
                let saved = cookies.load()
                if !saved.isEmpty {
                    let present = Set(await liveCookies().map(\.key))
                    for entry in saved where !present.contains(entry.key) {
                        guard let cookie = entry.cookie else { continue }
                        await withCheckedContinuation { continuation in store.httpCookieStore.setCookie(cookie) { continuation.resume() } }
                    }
                }
                cookiesRestored = true
            }
        }
        await restoring?.value
    }

    /// Only after a restore, so a cookie the store lost while Rick was closed is put back before the backup is rewritten.
    private func saveCookies() async {
        guard let cookies, cookiesRestored else { return }
        cookies.save(await liveCookies())
    }

    // MARK: Pages

    /// Runs `work` on the main actor with a hard timeout. Returns nil when `tab` opens a dialog first: a page waiting on a dialog never answers its script.
    private static func race<T: Sendable>(_ limit: Duration, held tab: WebKitTab, _ work: @escaping @MainActor () async throws -> T) async throws -> T? {
        let race = Race<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.continuation = continuation
                race.tasks = [
                    Task { @MainActor in
                        do { race.finish(.success(try await work())) } catch { race.finish(.failure(error)) }
                    },
                    Task { @MainActor in
                        try? await Task.sleep(for: limit)
                        if !Task.isCancelled { race.finish(.failure(WebKitError.timedOut(seconds: Int(limit.components.seconds)))) }
                    }
                ]
                // Last, since it answers at once when a dialog is already open and `finish` must then find the tasks to cancel.
                race.unwatch = tab.whenHeld { race.finish(.success(nil)) }
            }
        } onCancel: {
            Task { @MainActor in race.finish(.failure(CancellationError())) }
        }
    }

    @MainActor private final class Race<T: Sendable> {
        var continuation: CheckedContinuation<T?, any Error>?
        var tasks: [Task<Void, Never>] = []
        var unwatch: (@MainActor () -> Void)?

        func finish(_ result: Result<T?, any Error>) {
            guard let continuation else { return }
            self.continuation = nil
            tasks.forEach { $0.cancel() }
            unwatch?()
            unwatch = nil
            continuation.resume(with: result)
        }
    }

    /// Runs the JavaScript `expression` in the agent world of `tab`'s frame `slot` (0 is the main frame) and returns its JSON.
    /// Nil means a dialog opened and the script will not answer; `.null` means the script returned nothing.
    private func call(_ tab: WebKitTab, _ expression: String, _ arguments: [String: any Sendable] = [:], slot: Int = 0) async throws -> JSONValue? {
        if tab.crashed { throw Self.crashedPage }
        if tab.held != nil { throw Self.dialogOpen }
        lastActive = .now
        let web = tab.webView, body = WebKitScript.call(expression)
        let frame: WKFrameInfo?
        if slot == 0 { frame = nil } else if let known = tab.frame(slot) { frame = known.info } else { throw Self.stale }
        do {
            let raw = try await Self.race(Self.callLimit, held: tab) {
                (try await web.callAsyncJavaScript(body, arguments: arguments, in: frame, contentWorld: Self.world) as? String) ?? "null"
            }
            return try raw.map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        } catch let error as WKError where error.code == .javaScriptInvalidFrameTarget {
            tab.drop(slot: slot)
            throw Self.stale
        } catch let error as WKError where error.code == .javaScriptExceptionOccurred {
            throw ChatError.invalidRequest("The page blocked that. Read the page again.")
        }
    }

    private func currentTab() throws -> WebKitTab {
        try requireRunning()
        judge = judgeProvider() ?? judge
        guard let newest = pages.keys.max() else { current = nil; throw ChatError.invalidRequest("No tab is open. Use open with a web address.") }
        if let current, let tab = pages[current] { tab.lastUsed = .now; return tab }
        if current != nil { notes.append("The tab in use was closed; now on t\(newest).") }
        current = newest
        let tab = pages[newest]!
        tab.lastUsed = .now
        return tab
    }

    private func target(_ ref: String) throws -> (n: Int, slot: Int) {
        guard let match = ref.trimmingCharacters(in: .whitespaces).wholeMatch(of: /e(\d{1,5})/), let value = Int(match.1) else {
            throw ChatError.invalidRequest("Use a ref such as e12 from the latest read.")
        }
        return (value % Self.slotSize, value / Self.slotSize)
    }

    private func state(_ tab: WebKitTab, extra: [String] = []) async -> PageState {
        var title = tab.webView.title ?? "", url = BrowserURL.display(tab.webView.url?.absoluteString ?? "")
        if tab.held == nil, !tab.crashed, let page = try? await call(tab, "rick.state()") {
            title = page["title"]?.string ?? title
            url = page["url"]?.string ?? url
        }
        let waiting = tab.held.map { ["A \($0.kind) dialog is open: \"\(Page.clip($0.message, 200))\". Use dialog with accept true or false to answer it; any other action declines it."] } ?? []
        defer { notes = [] }
        return PageState(tab: tab.label, title: title, url: url, notes: notes + extra + tab.takeNotes() + waiting + tab.takeStopped())
    }

    /// Waits for the main frame to stop loading, up to `loadLimit`. False when it did not.
    private func settle(_ tab: WebKitTab, grace: Duration = .zero) async -> Bool {
        try? await Task.sleep(for: grace)
        let end = ContinuousClock.now + Self.loadLimit
        while !tab.isSettled, !Task.isCancelled {
            lastActive = .now
            if ContinuousClock.now >= end { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    /// After an input: waits for any navigation it started, follows a tab it opened or closed, and says what changed.
    private func afterAction(_ tab: WebKitTab, known: Set<Int>, before: (url: URL?, title: String?)) async throws -> PageState {
        var extra: [String] = []
        if !(await settle(tab, grace: .milliseconds(300))) { extra.append("The page was still loading after 15 seconds.") }
        var target = tab
        if let opened = pages.keys.filter({ !known.contains($0) }).max().flatMap({ pages[$0] }) {
            current = opened.id; target = opened
            extra.append("A new tab opened; now on \(opened.label).")
            _ = await settle(opened)
        } else if pages[tab.id] == nil {
            guard let last = pages.keys.max().flatMap({ pages[$0] }) else { current = nil; throw ChatError.invalidRequest("The tab closed and no tab is left. Use open with a web address.") }
            current = last.id; target = last
            extra.append("The tab closed itself; now on \(last.label).")
        } else {
            if tab.webView.url != before.url { extra.append("The address changed.") }
            if tab.webView.title != before.title { extra.append("The page title changed.") }
        }
        return await state(target, extra: extra)
    }

    /// Looks up `ref`, runs `body` against its frame, then reports the page. `body` throws the stale-ref error when its element is gone.
    private func act(_ ref: String, _ body: (WebKitTab, _ n: Int, _ slot: Int) async throws -> Void) async throws -> PageState {
        try requireFreshLook()
        let tab = try currentTab(), (n, slot) = try target(ref)
        let known = Set(pages.keys), before = (tab.webView.url, tab.webView.title)
        tab.invalidate()
        try await body(tab, n, slot)
        return try await afterAction(tab, known: known, before: before)
    }

    private func point(_ spot: JSONValue, slot: Int) {
        guard slot == 0, case .number(let x)? = spot["x"], case .number(let y)? = spot["y"] else { return }
        presence.cursor = CGPoint(x: x, y: y)
    }

    private static func explain(_ error: NSError) -> String {
        switch URLError.Code(rawValue: error.code) {
        case .notConnectedToInternet, .dataNotAllowed: "There is no internet connection."
        case .cannotFindHost, .dnsLookupFailed: "That address could not be found."
        case .timedOut: "The site did not answer in 20 seconds."
        case .cannotConnectToHost, .networkConnectionLost: "The site did not answer."
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected: "The site's security certificate is not trusted."
        case .unsupportedURL, .appTransportSecurityRequiresSecureConnection, .badURL: "The browser blocks that address."
        default: "The page failed to load (\(error.localizedDescription))."
        }
    }

    // MARK: BrowserDriving

    package func open(_ url: URL, newTab: Bool) async throws -> PageState {
        try requireRunning()
        judge = judgeProvider() ?? judge
        await restoreCookiesOnce()
        let tab = try (newTab || pages.isEmpty ? addTab() : currentTab())
        current = tab.id
        tab.crashed = false; tab.failure = nil; tab.refusedDownload = false; tab.stopped = []; tab.settled = false
        tab.invalidate()
        presence.handoff = nil
        tab.webView.load(URLRequest(url: url, timeoutInterval: 20))
        let loaded = await settle(tab)
        if let stop = tab.takeStopped().first { throw ChatError.invalidRequest(stop) }
        if tab.refusedDownload { throw ChatError.invalidRequest("That address is a file download. Rick does not download files.") }
        if let failure = tab.failure { throw ChatError.invalidRequest(Self.explain(failure)) }
        return await state(tab, extra: loaded ? [] : ["The page was still loading after 15 seconds; this is what has loaded so far."])
    }

    /// Main frame first, then each frame the page reported (same-origin or not); a frame's refs are offset by its slot so one ref names one element.
    package func snapshot(fresh: Bool) async throws -> PageSnapshot {
        let tab = try currentTab()
        if !fresh, let cache = tab.cache, cache.generation == tab.generation { return cache.snapshot }
        let generation = tab.generation
        guard let page = try await call(tab, "rick.inspect()"), page != .null else { throw ChatError.invalidRequest("The page is not ready. Try again.") }
        var lines = page["lines"]?.array?.compactMap(\.string) ?? [], handoff = page["handoff"]?.string, cut = page["cut"] == .bool(true)
        var capped = page["capped"]?.int ?? 0
        for frame in tab.frames {
            guard let inner = try? await call(tab, "rick.inspect()", slot: frame.slot), let found = inner["lines"]?.array?.compactMap(\.string), !found.isEmpty else { continue }
            let offset = frame.slot * Self.slotSize
            lines.append("iframe \(frame.info.request.url?.host(percentEncoded: false) ?? "")")
            lines += found.map { $0.replacing(/^\[e(\d{1,5})\]/) { "[e\((Int($0.1) ?? 0) + offset)]" } }
            handoff = handoff ?? inner["handoff"]?.string
            cut = cut || inner["cut"] == .bool(true)
            capped = max(capped, inner["capped"]?.int ?? 0)
        }
        let snapshot = PageSnapshot(state: await state(tab), lines: lines, handoff: handoff, cut: cut, capped: capped)
        needsFreshLook = false
        if generation == tab.generation { tab.cache = (generation, snapshot) }
        noteHandoff(handoff)
        return snapshot
    }

    package func element(_ ref: String) async throws -> ElementInfo {
        try requireFreshLook()
        let tab = try currentTab(), (n, slot) = try target(ref)
        guard let page = try await call(tab, "rick.info(n)", ["n": n], slot: slot), page != .null else { throw Self.stale }
        if let kind = page["handoff"]?.string { noteHandoff(kind) }
        return ElementInfo(label: page["label"]?.string ?? "", tag: page["tag"]?.string ?? "", type: page["type"]?.string ?? "", href: page["href"]?.string ?? "",
                           submit: page["submit"] == .bool(true), secret: page["secret"] == .bool(true), formPassword: page["formPassword"] == .bool(true),
                           handoff: page["handoff"]?.string, host: page["host"]?.string ?? "", text: page["text"]?.string ?? "", formSubmits: page["formSubmits"]?.string ?? "")
    }

    package func click(_ ref: String) async throws -> PageState { try await pointer(ref, "left") }
    package func hover(_ ref: String) async throws -> PageState { try await pointer(ref, "hover") }
    package func rightClick(_ ref: String) async throws -> PageState { try await pointer(ref, "right") }
    package func doubleClick(_ ref: String) async throws -> PageState { try await pointer(ref, "double") }

    private func pointer(_ ref: String, _ kind: String) async throws -> PageState {
        try await act(ref) { tab, n, slot in
            // A dialog opened by the handler leaves no answer; the dialog is the page's answer.
            guard let spot = try await call(tab, "rickWK.click(n, kind)", ["n": n, "kind": kind], slot: slot) else { return }
            guard spot != .null else { throw Self.stale }
            if spot["covered"] == .bool(true) { throw Self.covered }
            point(spot, slot: slot)
        }
    }

    package func type(_ ref: String, text: String, submit: Bool) async throws -> PageState {
        try await act(ref) { tab, n, slot in
            guard let info = try await call(tab, "rick.info(n)", ["n": n], slot: slot), info != .null else { throw Self.stale }
            if info["secret"] == .bool(true) || SecretGuard.looksSecret(text) { throw Self.noSecrets }
            guard let done = try await call(tab, "rickWK.fill(n, text, enter)", ["n": n, "text": text, "enter": submit], slot: slot) else { return }
            guard done == .bool(true) else { throw Self.stale }
        }
    }

    /// Presses a key such as Enter, Tab or Escape on the focused element. Not part of `BrowserDriving`.
    package func pressKey(_ name: String) async throws -> PageState {
        try requireFreshLook()
        let tab = try currentTab()
        let known = Set(pages.keys), before = (tab.webView.url, tab.webView.title)
        tab.invalidate()
        _ = try await call(tab, "rickWK.press(name)", ["name": name])
        return try await afterAction(tab, known: known, before: before)
    }

    package func select(_ ref: String, option: String) async throws -> PageState {
        try await act(ref) { tab, n, slot in
            guard let chosen = try await call(tab, "rick.choose(n, wanted)", ["n": n, "wanted": option], slot: slot) else { return }
            guard let name = chosen.string else { throw ChatError.invalidRequest("That ref is not a select list. Read the page again.") }
            guard !name.isEmpty else { throw ChatError.invalidRequest("No option matches \"\(Page.clip(option, 60))\". Read the page to see the options.") }
        }
    }

    package func scroll(_ direction: String) async throws -> String {
        try requireFreshLook()
        let tab = try currentTab()
        tab.invalidate()
        let place = try await call(tab, "rick.scroll(direction)", ["direction": ["up", "top", "bottom"].contains(direction) ? direction : "down"])
        return "Scrolled. Position \(place?.string ?? "unknown") pixels."
    }

    /// With `text`, polls the page for it; without, waits the time out and until the page has been quiet (loaded, no new resources) for two checks. Main frame only.
    package func wait(text: String?, seconds: Double) async throws -> (found: Bool, state: PageState) {
        let tab = try currentTab()
        let end = ContinuousClock.now + .seconds(min(max(seconds, 0.5), 15))
        var found = text == nil
        if let text {
            while !found, ContinuousClock.now < end, !Task.isCancelled {
                found = try await call(tab, "rick.hasText(text)", ["text": text]) == .bool(true)
                if !found { try? await Task.sleep(for: .milliseconds(300)) }
            }
        } else {
            var last = "", calm = 0
            while ContinuousClock.now < end, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                let now = (try? await call(tab, "rickWK.quiet()"))?.string ?? ""
                calm = now == last && now.hasPrefix("complete") && tab.isSettled ? calm + 1 : 0
                last = now
                if calm >= 2 { break }
            }
            _ = await settle(tab)
        }
        tab.invalidate()
        return (found, await state(tab))
    }

    package func tabs() async throws -> [TabInfo] {
        try requireRunning()
        if !pages.isEmpty { _ = try currentTab() }
        return pages.keys.sorted().compactMap { pages[$0] }.map {
            TabInfo(id: $0.label, title: Page.clip($0.webView.title ?? "", 80), url: BrowserURL.display($0.webView.url?.absoluteString ?? ""), current: $0.id == current)
        }
    }

    private func find(_ id: String) throws -> WebKitTab {
        guard let match = id.wholeMatch(of: /t(\d{1,9})/), let tab = pages[Int(match.1) ?? 0] else {
            throw ChatError.invalidRequest("No tab \(id). Use tabs to see what is open.")
        }
        return tab
    }

    package func switchTab(_ id: String) async throws -> PageState {
        _ = try? currentTab()
        try requireRunning()
        let tab = try find(id)
        current = tab.id
        tab.lastUsed = .now
        tab.invalidate()
        return await state(tab)
    }

    package func closeTab(_ id: String) async throws {
        _ = try? currentTab()
        try requireRunning()
        pageClosed(try find(id))
    }

    public func close() async {
        saving?.cancel()
        await saveCookies()
        for tab in pages.values { tab.shutdown() }
        pages = [:]; current = nil; notes = []; needsFreshLook = false
        presence.handoff = nil
        presence.pausedBy = nil
        stopWatching()
    }

    // MARK: Own-window actions

    package func screenshot() async throws -> Data { try await screenshot(fullPage: false) }

    /// The visible part of the page as PNG data, or with `fullPage` its whole scrollable area up to 4000 by 8000 points. Full page is best effort: WebKit may only render what the view's size shows.
    public func screenshot(fullPage: Bool) async throws -> Data {
        let tab = try currentTab()
        let snapshot = WKSnapshotConfiguration()
        if fullPage, let size = try await call(tab, "[document.documentElement.scrollWidth, document.documentElement.scrollHeight]")?.array, size.count == 2,
           case .number(let width) = size[0], case .number(let height) = size[1] {
            snapshot.rect = CGRect(x: 0, y: 0, width: min(width, 4000), height: min(height, 8000))
        }
        let web = tab.webView
        let area = snapshot.rect.isNull ? web.bounds.size : snapshot.rect.size
        let longEdge = max(area.width, area.height) * Self.pixelScale(of: web)
        if longEdge > Self.snapshotLongEdge { snapshot.snapshotWidth = NSNumber(value: Double(area.width * Self.snapshotLongEdge / longEdge)) }
        let image = try await Self.race(Self.callLimit, held: tab) { Self.cgImage(try await web.takeSnapshot(configuration: snapshot)) }
        guard let image = image.flatMap({ $0 }), let data = await Self.png(image), !data.isEmpty else { throw ChatError.invalidRequest("The page could not be captured. Read the page for its text instead.") }
        return data
    }

    /// A full-page snapshot of 4000 by 8000 points is 12000 by 24000 pixels on a 3x screen, a gigabyte of bitmap, so the picture is held to this many pixels on its longer side.
    private static let snapshotLongEdge: CGFloat = 4096

    private static func pixelScale(of web: WKWebView) -> CGFloat {
        #if canImport(UIKit)
        web.traitCollection.displayScale
        #else
        web.window?.backingScaleFactor ?? 2
        #endif
    }

    private static func cgImage(_ image: PlatformImage) -> CGImage? {
        #if canImport(UIKit)
        image.cgImage
        #else
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
    }

    /// Off the main actor: encoding a screenful of pixels takes long enough to drop frames.
    @concurrent private static func png(_ image: CGImage) async -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// The page's text as `innerText`, up to 200000 characters. Unlike `snapshot`, it does not hide what the snapshot marks secret, so it is for the host's own use.
    public func readableText() async throws -> String {
        try await call(try currentTab(), "rickWK.text()")?.string ?? ""
    }

    /// Presses on `ref`, moves to `target` in ten steps, and releases there; a draggable element also gets the HTML drag events. Both must be in the same frame.
    package func drag(_ ref: String, to target: String) async throws -> PageState {
        try await act(ref) { tab, n, slot in
            let (m, other) = try self.target(target)
            guard other == slot else { throw ChatError.invalidRequest("Drag needs both elements in the same frame.") }
            guard let spot = try await call(tab, "rickWK.drag(from, to)", ["from": n, "to": m], slot: slot) else { return }
            guard spot != .null else { throw Self.stale }
            if spot["covered"] == .bool(true) { throw Self.covered }
            point(spot, slot: slot)
        }
    }

    /// Hands the file to the page's `input:file` as a File object, because a script cannot open WebKit's file chooser. Up to 10 MB: the bytes travel as text.
    package func upload(_ ref: String, file: URL) async throws -> PageState {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= Self.uploadLimit else { throw ChatError.invalidRequest("That file is larger than 10 MB, which is the most Rick can hand to a page in this browser.") }
        let bytes = try await Task.detached { try Data(contentsOf: file) }.value
        let type = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return try await act(ref) { tab, n, slot in
            let done = try await call(tab, "rickWK.upload(n, data, name, type)", ["n": n, "data": bytes.base64EncodedString(), "name": file.lastPathComponent, "type": type], slot: slot)
            if done == .null { throw ChatError.invalidRequest("That ref is not a file input. Use find for input:file.") }
        }
    }

    package func pendingDialog() async -> DialogInfo? {
        guard let tab = current.flatMap({ pages[$0] }), let held = tab.held else { return nil }
        return DialogInfo(kind: held.kind, message: held.message, host: tab.webView.url.map(BrowserURL.authority) ?? "")
    }

    package func answerDialog(accept: Bool, text: String?) async throws -> PageState {
        try requireFreshLook()
        let tab = try currentTab()
        guard tab.held != nil else { throw ChatError.invalidRequest("No dialog is open.") }
        let known = Set(pages.keys), before = (tab.webView.url, tab.webView.title)
        tab.invalidate()
        tab.answer(accept, text)
        return try await afterAction(tab, known: known, before: before)
    }

    // MARK: History

    package func goBack() async throws -> PageState { try await travel { $0.goBack() } }
    package func goForward() async throws -> PageState { try await travel { $0.goForward() } }
    package func reload() async throws -> PageState { try await travel { $0.reload() } }

    private func travel(_ step: (WKWebView) -> WKNavigation?) async throws -> PageState {
        let tab = try currentTab()
        tab.crashed = false; tab.failure = nil; tab.stopped = []; tab.settled = false
        tab.invalidate()
        guard step(tab.webView) != nil else { tab.settled = true; throw ChatError.invalidRequest("There is no page to go to.") }
        let loaded = await settle(tab)
        if let stop = tab.takeStopped().first { throw ChatError.invalidRequest(stop) }
        if let failure = tab.failure { throw ChatError.invalidRequest(Self.explain(failure)) }
        return await state(tab, extra: loaded ? [] : ["The page was still loading after 15 seconds; this is what has loaded so far."])
    }
}

extension WebKitBrowser: BrowserPreviewing {
    public var activity: BrowserActivity? {
        guard presence.tabCount > 0 else { return nil }
        let web = presence.webView
        return BrowserActivity(title: web?.title ?? "", url: web?.url, holder: presence.pausedBy == .user ? .person : .rick,
                               busy: lastActive.map { ContinuousClock.now - $0 < Self.busyWindow } ?? false, tabs: presence.tabCount)
    }

    /// The visible part of the current tab, its width in points chosen so the longer side stays within `maxDimension` pixels.
    public func preview(maxDimension: Int) async -> CGImage? {
        guard maxDimension > 0, let tab = current.flatMap({ pages[$0] }) else { return nil }
        let web = tab.webView
        guard web.bounds.width > 0, web.bounds.height > 0 else { return nil }
        let snapshot = WKSnapshotConfiguration()
        let fit = CGFloat(maxDimension) / (max(web.bounds.width, web.bounds.height) * Self.pixelScale(of: web))
        snapshot.snapshotWidth = NSNumber(value: Double(web.bounds.width * min(fit, 1)))
        let image = try? await Self.race(Self.callLimit, held: tab) { Self.cgImage(try await web.takeSnapshot(configuration: snapshot)) }
        return image.flatMap { $0 }
    }

    public func deliver(_ input: BrowserInput) async {
        guard presence.pausedBy == .user, let tab = current.flatMap({ pages[$0] }) else { return }
        let (expression, arguments): (String, [String: any Sendable]) = switch input {
        case .tap(let x, let y): ("rickWK.tapAt(x, y)", ["x": x, "y": y])
        case .scroll(let dx, let dy): ("rickWK.scrollBy(dx, dy)", ["dx": dx, "dy": dy])
        case .text(let text): ("rickWK.typeText(text)", ["text": text])
        case .key(let name): ("rickWK.key(name)", ["name": name])
        }
        _ = try? await call(tab, expression, arguments)
    }

    public func takeOver() { pause() }

    public func giveBack() {
        guard presence.pausedBy == .user else { return }
        resume()
        needsFreshLook = true
    }
}

/// Receives the "I am a frame" message of each subframe. One instance serves every tab; a page-opened window shares its opener's content controller.
@MainActor
private final class FrameHook: NSObject, WKScriptMessageHandler {
    weak var browser: WebKitBrowser?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) { browser?.frameAppeared(message) }
}
