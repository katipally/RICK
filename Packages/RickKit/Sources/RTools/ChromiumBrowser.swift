import AppKit
import Foundation
import RHome
import os
import RChat

/// Load, crash and dialog state the browser reports, updated in event order.
final class PageEvents: Sendable {
    private struct State {
        var loading: [String: Set<String>] = [:]
        var crashed = Set<String>()
        var dialogs: [String: [String]] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    static let dialogLimit = 10

    /// A page's frame id equals its target id.
    func isLoading(_ tab: String) -> Bool { state.withLock { $0.loading.values.contains { $0.contains(tab) } } }
    func isCrashed(_ session: String) -> Bool { state.withLock { $0.crashed.contains(session) } }
    func clearCrash(_ session: String) { state.withLock { _ = $0.crashed.remove(session) } }
    func takeDialogs(_ session: String) -> [String] { state.withLock { $0.dialogs.removeValue(forKey: session) ?? [] } }

    /// Returns how to answer a dialog this event opened: alerts and leave-page prompts are accepted, questions are declined.
    func handle(_ event: CDPEvent) -> Bool? {
        state.withLock { state -> Bool? in
            switch event.method {
            case "Page.frameStartedLoading": if let frame = event.params["frameId"]?.string { state.loading[event.session ?? "", default: []].insert(frame) }
            case "Page.frameStoppedLoading": if let frame = event.params["frameId"]?.string { state.loading[event.session ?? ""]?.remove(frame) }
            case "Inspector.targetCrashed": if let session = event.session { state.crashed.insert(session); state.loading[session] = nil }
            case "Page.javascriptDialogOpening":
                let kind = event.params["type"]?.string ?? "alert"
                if let session = event.session {
                    state.dialogs[session, default: []].append("\(kind) \"\(Page.clip(event.params["message"]?.string ?? "", 100))\"")
                    state.dialogs[session] = Array(state.dialogs[session]!.suffix(Self.dialogLimit))
                }
                return kind == "alert" || kind == "beforeunload"
            default: break
            }
            return nil
        }
    }
}

/// Stops a tab from navigating to a site the person has not allowed, before the request leaves. DevTools pauses every document request; each is continued or failed here.
final class NavigationGuard: Sendable {
    typealias Judge = @Sendable (String) async -> String?
    /// Set by `browse` around a call. Gets a host and answers nil to let the page go there, or the reason to stop it. Without one every page may go anywhere.
    @TaskLocal static var judge: Judge?
    private struct State {
        var judge: Judge?
        var tabs: [String: String] = [:]
        var stopped: [String] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Pauses every document request of a session, so `route` can judge it.
    static let documentPatterns: [String: any Sendable] = ["patterns": [["urlPattern": "*", "resourceType": "Document"]]]

    func attach(session: String, tab: String) { state.withLock { $0.tabs[session] = tab } }
    /// Keeps the newest judge, so a page that navigates after the call that loaded it is still judged.
    func use(_ judge: Judge?) { if let judge { state.withLock { $0.judge = judge } } }
    func takeStopped() -> [String] { state.withLock { let all = $0.stopped; $0.stopped = []; return all } }

    /// A tab the page opened by itself (a popup, a link to a new tab) is attached by the browser and held before its first request, so it is guarded before it is let go.
    /// Anything else the browser attaches is let go as it is.
    func adopt(_ event: CDPEvent, on connection: CDPConnection) async {
        guard let session = event.params["sessionId"]?.string else { return }
        if let info = event.params["targetInfo"], info["type"]?.string == "page", let tab = info["targetId"]?.string {
            attach(session: session, tab: tab)
            _ = try? await connection.send("Fetch.enable", Self.documentPatterns, session: session)
        }
        if event.params["waitingForDebugger"] == .bool(true) { _ = try? await connection.send("Runtime.runIfWaitingForDebugger", session: session) }
    }

    /// Only a tab's own frame is judged: a page's frame id equals its target id. Frames inside a page load as they are.
    func route(_ event: CDPEvent, on connection: CDPConnection) async {
        guard let id = event.params["requestId"]?.string else { return }
        let (judge, tab) = state.withLock { ($0.judge, $0.tabs[event.session ?? ""]) }
        var reason: String?
        if let judge, let tab, tab == event.params["frameId"]?.string, let host = event.params["request"]?["url"]?.string.flatMap(URL.init(string:))?.host(percentEncoded: false)?.lowercased() {
            reason = await judge(host)
        }
        if let reason { state.withLock { $0.stopped.append("A page navigation was stopped. " + reason) } }
        let params: [String: any Sendable] = reason == nil ? ["requestId": id] : ["requestId": id, "errorReason": "BlockedByClient"]
        _ = try? await connection.send(reason == nil ? "Fetch.continueRequest" : "Fetch.failRequest", params, session: event.session)
    }
}

extension JSONValue {
    var double: Double? { if case .number(let value) = self { value } else { nil } }
}

/// One Chromium window that Rick starts, drives over DevTools and closes. The user's own browser is never attached to or closed.
public actor ChromiumBrowser: BrowserDriving {
    private struct Running {
        let transport: PipeTransport
        let connection: CDPConnection
    }

    static let loadLimit = Duration.seconds(15)
    private let root: URL
    private let support: URL
    private let applications: [URL]
    private let wantsRealProfile: @Sendable () async -> Bool
    private let allowedBrowsers: @Sendable () async -> Set<String>?
    private let extraArguments: [String]
    private let displays: @Sendable () async -> [CGRect]
    private let idleLimit: Duration
    private let fetchBrowser: (@Sendable (URL) async throws -> BrowserInstall)?
    private var installing: Task<BrowserInstall, Error>?
    private let events = PageEvents()
    private let navigation = NavigationGuard()
    private var running: Running?
    private var launching: PipeTransport?
    /// The newest browser process, readable without the actor so a quit that ran out of time can still end it.
    private nonisolated let newest = OSAllocatedUnfairLock<PipeTransport?>(initialState: nil)
    /// Counts closes, so a launch that a close overtook knows to stop.
    private var epoch = 0
    private var closing: Task<Void, Never>?
    private var idle: Task<Void, Never>?
    /// A page is waiting for the user's own hands, so the window stays open until Rick looks again.
    private var handedOff = false
    private var notes: [String] = []
    private var sessions: [String: String] = [:]
    private var numbers: [String: Int] = [:]
    private var current: String?
    private var cache: (tab: String, snapshot: PageSnapshot)? { didSet { if cache == nil { generation += 1 } } }
    /// Counts cache clears, so a read that started before one is not stored after it.
    private var generation = 0
    private var raised: String?

    /// `root` holds `clean` and `real`. `wantsRealProfile` is asked at every launch, so turning consent off takes effect at once.
    /// `allowedBrowsers` names the browsers whose logins may be copied, or is nil for any; it is asked at every launch too.
    /// With none installed, `agreeToDownload` is shown the card for downloading Chrome for Testing into `root`; without it nothing is ever downloaded.
    public init(root: URL, wantsRealProfile: @escaping @Sendable () async -> Bool, allowedBrowsers: @escaping @Sendable () async -> Set<String>? = { nil },
                agreeToDownload: (@Sendable (String) async throws -> Void)? = nil) {
        self.init(root: root, wantsRealProfile: wantsRealProfile, allowedBrowsers: allowedBrowsers, support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
                  applications: BrowserLocator.defaultFolders, extraArguments: [], displays: ChromiumBrowser.screens, idleLimit: .seconds(600),
                  fetchBrowser: Self.downloader(agreeToDownload))
    }

    private static func downloader(_ agree: (@Sendable (String) async throws -> Void)?) -> (@Sendable (URL) async throws -> BrowserInstall)? {
        guard let agree else { return nil }
        return { folder in try await ChromeForTesting().install(into: folder, agree: agree) }
    }

    init(root: URL, wantsRealProfile: @escaping @Sendable () async -> Bool, allowedBrowsers: @escaping @Sendable () async -> Set<String>? = { nil },
         support: URL, applications: [URL], extraArguments: [String], displays: @escaping @Sendable () async -> [CGRect], idleLimit: Duration,
         fetchBrowser: (@Sendable (URL) async throws -> BrowserInstall)? = nil) {
        self.root = root; self.wantsRealProfile = wantsRealProfile; self.allowedBrowsers = allowedBrowsers; self.support = support; self.applications = applications
        self.extraArguments = extraArguments; self.displays = displays; self.idleLimit = idleLimit; self.fetchBrowser = fetchBrowser
    }

    /// Visible screen areas with the origin at the top left of the main display, the space DevTools window bounds use.
    private static let screens: @Sendable () async -> [CGRect] = {
        await MainActor.run {
            guard let main = NSScreen.screens.first else { return [] }
            return NSScreen.screens.map { CGRect(x: $0.visibleFrame.minX, y: main.frame.maxY - $0.visibleFrame.maxY, width: $0.visibleFrame.width, height: $0.visibleFrame.height) }
        }
    }

    /// The bounds to move a window to when it lies off every screen, for example after the display it was on was unplugged.
    static func visibleBounds(_ window: CGRect, in screens: [CGRect]) -> CGRect? {
        guard let main = screens.first else { return nil }
        let seen = screens.contains { let overlap = $0.intersection(window); return overlap.width >= 100 && overlap.height >= 100 }
        return seen ? nil : CGRect(x: main.minX + 40, y: main.minY + 40, width: min(1200, main.width - 80), height: min(900, main.height - 80))
    }

    // MARK: Lifecycle

    /// Names of the supported browsers installed on this Mac, in the order Rick prefers them.
    public static func installedBrowsers() -> [String] { BrowserLocator.installed().map(\.name) }

    public var processID: pid_t? { (running?.transport ?? launching)?.pid }

    /// SIGKILLs the browser's process group at once and without waiting, for a quit that is out of time. Only while that browser still runs, so a reused pid is never hit.
    public nonisolated func killNow() {
        guard let transport = newest.withLock({ $0 }), transport.isRunning else { return }
        kill(-transport.pid, SIGKILL)
    }

    /// Ends the browser Rick started, and nothing else. Safe to call at any time.
    public func close() async {
        pauseIdle()
        epoch += 1
        if let stale = launching {
            await stale.finish(grace: .zero)
            // The launch that was waiting on it clears this only once it resumes, which may be after close returns.
            if launching === stale { launching = nil }
        }
        if let closing { return await closing.value }
        guard let browser = running else { return }
        running = nil; sessions = [:]; numbers = [:]; current = nil; cache = nil; raised = nil; notes = []; handedOff = false
        let task = Task {
            _ = try? await browser.connection.send("Browser.close", timeout: .seconds(3))
            await browser.transport.finish()
        }
        closing = task
        await task.value
        closing = nil
    }

    /// Consent off: stops any browser on the login copy, waiting for one already closing, then deletes the copy and confirms it is gone.
    public func revokeRealProfile() async throws {
        epoch += 1
        await closing?.value
        await close()
        try RealProfileCopy.delete(root.appending(path: "real"))
    }

    private func pauseIdle() { idle?.cancel(); idle = nil }

    private func touch() {
        pauseIdle()
        guard !handedOff else { return }
        idle = Task { [idleLimit] in
            try? await Task.sleep(for: idleLimit)
            guard !Task.isCancelled else { return }
            await self.close()
        }
    }

    private func live() throws -> CDPConnection {
        touch()
        guard let running, running.transport.isRunning else {
            throw ChatError.invalidRequest("No browser is open. Use open with a web address.")
        }
        return running.connection
    }

    private func ensureRunning() async throws -> CDPConnection {
        touch()
        if let running, running.transport.isRunning, await running.connection.isOpen { return running.connection }
        await closing?.value
        if running != nil {
            await close()
            notes.append("The browser was closed or crashed, so Rick started a new one. Earlier tabs are gone.")
        }
        let allowed = await allowedBrowsers(), epoch = epoch
        let install = try await browserToLaunch(allowed: allowed)
        let real = root.appending(path: "real"), clean = root.appending(path: "clean")
        try RealProfileCopy.secureFolder(root)
        var useReal = false
        let wantsReal = await wantsRealProfile() && !install.support.isEmpty && (allowed?.contains(install.name) ?? true)
        guard epoch == self.epoch else { throw Self.closedWhileStarting }
        if wantsReal {
            do {
                if let note = try RealProfileCopy.refresh(from: support.appending(path: install.support), browser: install.name, into: real) { notes.append(note) }
                useReal = true
            } catch {
                notes.append("\(error.localizedDescription) Rick is using a clean browser instead, so the user's logins are not available. Tell the user.")
            }
        } else {
            do { try RealProfileCopy.delete(real) } catch { notes.append("\(error.localizedDescription) Tell the user.") }
        }
        do { try await start(install, profile: useReal ? real : clean, epoch: epoch) }
        catch where useReal && epoch == self.epoch {
            notes.append("The browser would not start on the login copy. Rick is using a clean browser instead, so the user's logins are not available. Tell the user.")
            try await start(install, profile: clean, epoch: epoch)
        }
        return running!.connection
    }

    /// An installed browser, else the one Rick downloaded earlier, else (once a person agrees) a fresh download shared by every caller waiting on it.
    private func browserToLaunch(allowed: Set<String>?) async throws -> BrowserInstall {
        if let found = BrowserLocator.find(in: applications, preferring: { allowed?.contains($0) ?? false }) ?? BrowserLocator.downloaded(in: root) { return found }
        guard let fetchBrowser else { throw BrowserLocator.missing }
        let shared = installing, fetch = shared ?? Task { try await fetchBrowser(root) }
        installing = fetch
        defer { installing = nil }
        let install = try await withTaskCancellationHandler { try await fetch.value } onCancel: { fetch.cancel() }
        if shared == nil { notes.append("Rick downloaded Chrome for Testing, because no browser was installed. It starts with no logins.") }
        return install
    }

    private static let closedWhileStarting = ChatError.invalidRequest("The browser was closed while it was starting. Use open to try again.")
    /// Prompts are denied, and these are denied outright so no grant stored in a profile is ever used.
    private static let deniedPermissions = ["geolocation", "notifications", "audioCapture", "videoCapture", "clipboardReadWrite"]

    private func start(_ install: BrowserInstall, profile: URL, epoch: Int) async throws {
        try RealProfileCopy.secureFolder(profile)
        let arguments = ["--remote-debugging-pipe", "--user-data-dir=" + profile.path, "--profile-directory=Default", "--no-first-run",
                         "--no-default-browser-check", "--disable-sync", "--disable-features=Translate", "--deny-permission-prompts"] + extraArguments + ["about:blank"]
        let previous = NSWorkspace.shared.frontmostApplication
        ComputerTrace.focus("ChromiumBrowser.start spawn", detail: install.name)
        let transport = try PipeTransport.spawn(install.executable.path, arguments: arguments)
        launching = transport
        newest.withLock { $0 = transport }
        defer { launching = nil }
        let connection = CDPConnection(transport.link)
        let events = events, navigation = navigation
        await connection.onEvent { [weak connection] event in
            if event.method == "Fetch.requestPaused" {
                if let connection { Task { await navigation.route(event, on: connection) } }
                return
            }
            if event.method == "Target.attachedToTarget" {
                if let connection { Task { await navigation.adopt(event, on: connection) } }
                return
            }
            guard let accept = events.handle(event) else { return }
            Task { _ = try? await connection?.send("Page.handleJavaScriptDialog", ["accept": accept], session: event.session) }
        }
        do { _ = try await connection.send("Browser.getVersion", timeout: .seconds(20)) }
        catch {
            await transport.finish(grace: .zero)
            throw epoch == self.epoch ? ChatError.unavailable("\(install.name) did not start. If it is stuck, quit it and try again.") : Self.closedWhileStarting
        }
        _ = try? await connection.send("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true])
        _ = try? await connection.send("Browser.setDownloadBehavior", ["behavior": "deny"])
        for permission in Self.deniedPermissions { _ = try? await connection.send("Browser.setPermission", ["permission": ["name": permission], "setting": "denied"]) }
        guard epoch == self.epoch else {
            await transport.finish(grace: .zero)
            throw Self.closedWhileStarting
        }
        running = Running(transport: transport, connection: connection)
        await place(connection)
        // The browser raises itself while starting; hand the foreground back to whatever the user was in.
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == transport.pid { ComputerTrace.focus("ChromiumBrowser.start restore previous", target: previous?.processIdentifier); previous?.activate() }
    }

    private func place(_ connection: CDPConnection) async {
        for _ in 0..<20 {
            if let tab = try? await pages(connection).first?.id,
               let window = try? await connection.send("Browser.getWindowForTarget", ["targetId": tab]),
               let id = window["windowId"]?.double, let bounds = window["bounds"],
               let left = bounds["left"]?.double, let top = bounds["top"]?.double, let width = bounds["width"]?.double, let height = bounds["height"]?.double {
                if let fit = Self.visibleBounds(CGRect(x: left, y: top, width: width, height: height), in: await displays()) {
                    let target: [String: any Sendable] = ["left": Int(fit.minX), "top": Int(fit.minY), "width": Int(fit.width), "height": Int(fit.height), "windowState": "normal"]
                    _ = try? await connection.send("Browser.setWindowBounds", ["windowId": Int(id), "bounds": target])
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: Tabs and commands

    private func pages(_ connection: CDPConnection) async throws -> [(id: String, title: String, url: String)] {
        let infos = try await connection.send("Target.getTargets")["targetInfos"]?.array ?? []
        return infos.compactMap { info in
            guard info["type"]?.string == "page", let id = info["targetId"]?.string else { return nil }
            return (id, info["title"]?.string ?? "", info["url"]?.string ?? "")
        }
    }

    private func label(_ tab: String) -> String {
        if numbers[tab] == nil { numbers[tab] = numbers.count + 1 }
        return "t\(numbers[tab]!)"
    }

    /// The tab Rick is working in. If the user closed it, the newest remaining tab takes over.
    private func currentTab(_ connection: CDPConnection) async throws -> String {
        let open = try await pages(connection)
        guard let last = open.last else {
            current = nil
            throw ChatError.invalidRequest("No tab is open. Use open with a web address.")
        }
        if let current, open.contains(where: { $0.id == current }) { return current }
        if current != nil { notes.append("The tab in use was closed; now on \(label(last.id)).") }
        current = last.id
        return last.id
    }

    private func session(_ connection: CDPConnection, _ tab: String) async throws -> String {
        if let session = sessions[tab] { return session }
        let reply = try await connection.send("Target.attachToTarget", ["targetId": tab, "flatten": true])
        guard let session = reply["sessionId"]?.string else { throw ChatError.invalidRequest("That tab is gone. Use tabs to see what is open.") }
        sessions[tab] = session
        _ = try await connection.send("Page.enable", session: session)
        _ = try await connection.send("Fetch.enable", NavigationGuard.documentPatterns, session: session)
        navigation.attach(session: session, tab: tab)
        return session
    }

    private func command(_ connection: CDPConnection, _ method: String, _ params: [String: any Sendable] = [:], tab: String, timeout: Duration = .seconds(30)) async throws -> JSONValue {
        do {
            let session = try await session(connection, tab)
            navigation.use(NavigationGuard.judge)
            if events.isCrashed(session), method != "Page.navigate" { throw ChatError.invalidRequest("The page crashed. Use open to load it again.") }
            return try await connection.send(method, params, session: session, timeout: timeout)
        } catch let error as CDPError where ["No target", "Session with given id", "Target closed", "Inspected target"].contains(where: error.message.contains) {
            sessions[tab] = nil
            throw ChatError.invalidRequest("That tab was closed. Use tabs to see what is open.")
        }
    }

    private func evaluate(_ connection: CDPConnection, _ call: String, tab: String) async throws -> JSONValue {
        let world = try await command(connection, "Page.createIsolatedWorld", ["frameId": tab, "worldName": "rick"], tab: tab)
        guard let context = world["executionContextId"]?.double else { throw ChatError.invalidRequest("The page is not ready. Try again.") }
        let result = try await command(connection, "Runtime.evaluate",
            ["expression": "(globalThis.rick ??= \(BrowserScript.library)).\(call)", "contextId": Int(context), "returnByValue": true], tab: tab)
        if result["exceptionDetails"] != nil { throw ChatError.invalidRequest("The page blocked that. Read the page again.") }
        return result["result"]?["value"] ?? .null
    }

    private func literal(_ text: String) -> String {
        (try? String(data: JSONEncoder().encode(text), encoding: .utf8)) ?? "\"\""
    }

    private func index(_ ref: String) throws -> Int {
        guard let match = ref.trimmingCharacters(in: .whitespaces).wholeMatch(of: /e(\d{1,5})/) else {
            throw ChatError.invalidRequest("Use a ref such as e12 from the latest read.")
        }
        return Int(match.1)!
    }

    private let stale = ChatError.invalidRequest("That ref is out of date. Read the page again for fresh refs.")

    private func settle(_ tab: String, grace: Duration = .zero) async -> Bool {
        try? await Task.sleep(for: grace)
        let end = ContinuousClock.now + Self.loadLimit
        while events.isLoading(tab), !Task.isCancelled {
            if ContinuousClock.now >= end { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    private func state(_ connection: CDPConnection, _ tab: String, extra: [String] = []) async throws -> PageState {
        let page = try await evaluate(connection, "state()", tab: tab)
        let dialogs = sessions[tab].map(events.takeDialogs)?.map { "A page dialog was closed: \($0)" } ?? []
        defer { notes = [] }
        return PageState(tab: label(tab), title: page["title"]?.string ?? "", url: page["url"]?.string ?? "", notes: notes + extra + dialogs + navigation.takeStopped())
    }

    /// After an input: waits for any navigation it started and follows a tab it opened or closed.
    private func afterAction(_ connection: CDPConnection, _ tab: String, known: Set<String>) async throws -> PageState {
        var extra: [String] = []
        if !(await settle(tab, grace: .milliseconds(300))) { extra.append("The page was still loading after 15 seconds.") }
        let open = try await pages(connection)
        var target = tab
        if let opened = open.last(where: { !known.contains($0.id) }) {
            current = opened.id; target = opened.id
            extra.append("A new tab opened; now on \(label(opened.id)).")
            _ = await settle(opened.id)
        } else if !open.contains(where: { $0.id == tab }) {
            guard let last = open.last else { current = nil; throw ChatError.invalidRequest("The tab closed and no tab is left. Use open with a web address.") }
            current = last.id; target = last.id
            extra.append("The tab closed itself; now on \(label(last.id)).")
        }
        return try await state(connection, target, extra: extra)
    }

    private static func explain(_ reason: String) -> String {
        switch reason {
        case let r where r.contains("INTERNET_DISCONNECTED"): "There is no internet connection."
        case let r where r.contains("NAME_NOT_RESOLVED"): "That address could not be found."
        case let r where r.contains("CONNECTION") || r.contains("TIMED_OUT"): "The site did not answer."
        case let r where r.contains("CERT"): "The site's security certificate is not trusted."
        case let r where r.contains("UNSAFE_PORT") || r.contains("BLOCKED"): "The browser blocks that address."
        default: "The page failed to load (\(reason))."
        }
    }

    // MARK: BrowserDriving

    func open(_ url: URL, newTab: Bool) async throws -> PageState {
        handedOff = false
        let connection = try await ensureRunning()
        let existing = try await pages(connection)
        let tab: String
        if existing.isEmpty || newTab {
            let reply = try await connection.send("Target.createTarget", ["url": "about:blank", "newWindow": existing.isEmpty])
            guard let id = reply["targetId"]?.string else { throw ChatError.unavailable("The browser did not open a tab.") }
            tab = id; current = id
        } else {
            tab = try await currentTab(connection)
        }
        if let session = sessions[tab] { events.clearCrash(session) }
        let reply: JSONValue
        do { reply = try await command(connection, "Page.navigate", ["url": url.absoluteString], tab: tab, timeout: .seconds(20)) }
        catch let error as CDPError where error.message.hasSuffix("timed out.") { throw ChatError.invalidRequest("The site did not answer in 20 seconds.") }
        if let reason = reply["errorText"]?.string { throw ChatError.invalidRequest(navigation.takeStopped().first ?? Self.explain(reason)) }
        if reply["isDownload"] == .bool(true) { throw ChatError.invalidRequest("That address is a file download. Rick does not download files.") }
        cache = nil
        let loaded = await settle(tab)
        return try await state(connection, tab, extra: loaded ? [] : ["The page was still loading after 15 seconds; this is what has loaded so far."])
    }

    func snapshot(fresh: Bool) async throws -> PageSnapshot {
        let connection = try live()
        let tab = try await currentTab(connection)
        if !fresh, let cache, cache.tab == tab { return cache.snapshot }
        let stamp = generation
        let page = try await evaluate(connection, "inspect()", tab: tab)
        let snapshot = PageSnapshot(state: try await state(connection, tab), lines: page["lines"]?.array?.compactMap(\.string) ?? [],
                                    handoff: page["handoff"]?.string, cut: page["cut"] == .bool(true))
        if stamp == generation { cache = (tab, snapshot) }
        handedOff = snapshot.handoff != nil
        touch()
        let mark = snapshot.handoff.map { tab + $0 }
        if let mark, mark != raised { _ = try? await command(connection, "Page.bringToFront", tab: tab) }
        raised = mark
        return snapshot
    }

    func element(_ ref: String) async throws -> ElementInfo {
        let connection = try live()
        let page = try await evaluate(connection, "info(\(try index(ref)))", tab: try await currentTab(connection))
        guard page != .null else { throw stale }
        if page["handoff"]?.string != nil { handedOff = true; pauseIdle() }
        return ElementInfo(label: page["label"]?.string ?? "", tag: page["tag"]?.string ?? "", type: page["type"]?.string ?? "", href: page["href"]?.string ?? "",
                           submit: page["submit"] == .bool(true), secret: page["secret"] == .bool(true), formPassword: page["formPassword"] == .bool(true),
                           handoff: page["handoff"]?.string, host: page["host"]?.string ?? "", text: page["text"]?.string ?? "", formSubmits: page["formSubmits"]?.string ?? "")
    }

    func click(_ ref: String) async throws -> PageState {
        let connection = try live()
        let tab = try await currentTab(connection), n = try index(ref)
        let known = Set(try await pages(connection).map(\.id))
        cache = nil
        let spot = try await evaluate(connection, "point(\(n))", tab: tab)
        guard spot != .null else { throw stale }
        if spot["hit"] == .bool(true), let x = spot["x"]?.double, let y = spot["y"]?.double {
            let moves: [[String: any Sendable]] = [["type": "mouseMoved", "x": x, "y": y],
                                                   ["type": "mousePressed", "x": x, "y": y, "button": "left", "clickCount": 1],
                                                   ["type": "mouseReleased", "x": x, "y": y, "button": "left", "clickCount": 1]]
            for move in moves { _ = try await command(connection, "Input.dispatchMouseEvent", move, tab: tab) }
        } else {
            _ = try await evaluate(connection, "press(\(n))", tab: tab)
        }
        return try await afterAction(connection, tab, known: known)
    }

    func type(_ ref: String, text: String, submit: Bool) async throws -> PageState {
        let connection = try live()
        let tab = try await currentTab(connection)
        let known = Set(try await pages(connection).map(\.id))
        cache = nil
        guard try await evaluate(connection, "focus(\(try index(ref)))", tab: tab) == .bool(true) else { throw stale }
        _ = try await command(connection, "Input.insertText", ["text": text], tab: tab)
        if submit {
            for (type, text) in [("keyDown", "\r"), ("keyUp", "")] {
                var key: [String: any Sendable] = ["type": type, "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13]
                if !text.isEmpty { key["text"] = text }
                _ = try await command(connection, "Input.dispatchKeyEvent", key, tab: tab)
            }
        }
        return try await afterAction(connection, tab, known: known)
    }

    func select(_ ref: String, option: String) async throws -> PageState {
        let connection = try live()
        let tab = try await currentTab(connection)
        let known = Set(try await pages(connection).map(\.id))
        cache = nil
        let chosen = try await evaluate(connection, "choose(\(try index(ref)), \(literal(option)))", tab: tab)
        guard let name = chosen.string else { throw ChatError.invalidRequest("That ref is not a select list. Read the page again.") }
        guard !name.isEmpty else { throw ChatError.invalidRequest("No option matches \"\(Page.clip(option, 60))\". Read the page to see the options.") }
        return try await afterAction(connection, tab, known: known)
    }

    func scroll(_ direction: String) async throws -> String {
        let connection = try live()
        cache = nil
        let place = try await evaluate(connection, "scroll(\(literal(["up", "top", "bottom"].contains(direction) ? direction : "down")))", tab: try await currentTab(connection))
        return "Scrolled. Position \(place.string ?? "unknown") pixels."
    }

    func wait(text: String?, seconds: Double) async throws -> (found: Bool, state: PageState) {
        let connection = try live()
        let tab = try await currentTab(connection)
        let end = ContinuousClock.now + .seconds(min(max(seconds, 0.5), 15))
        var found = text == nil
        if let text {
            while !found, ContinuousClock.now < end, !Task.isCancelled {
                found = try await evaluate(connection, "hasText(\(literal(text)))", tab: tab) == .bool(true)
                if !found { try? await Task.sleep(for: .milliseconds(300)) }
            }
        } else {
            try? await Task.sleep(for: end - .now)
            _ = await settle(tab)
        }
        cache = nil
        return (found, try await state(connection, tab))
    }

    func tabs() async throws -> [TabInfo] {
        let connection = try live()
        let open = try await pages(connection)
        if !open.isEmpty { _ = try await currentTab(connection) }
        return open.map { TabInfo(id: label($0.id), title: Page.clip($0.title, 80), url: BrowserURL.display($0.url), current: $0.id == current) }
    }

    func switchTab(_ id: String) async throws -> PageState {
        let connection = try live()
        guard let tab = numbers.first(where: { "t\($0.value)" == id })?.key, try await pages(connection).contains(where: { $0.id == tab }) else {
            throw ChatError.invalidRequest("No tab \(id). Use tabs to see what is open.")
        }
        current = tab; cache = nil
        _ = try await connection.send("Target.activateTarget", ["targetId": tab])
        return try await state(connection, tab)
    }

    func closeTab(_ id: String) async throws {
        let connection = try live()
        guard let tab = numbers.first(where: { "t\($0.value)" == id })?.key else { throw ChatError.invalidRequest("No tab \(id). Use tabs to see what is open.") }
        _ = try await connection.send("Target.closeTarget", ["targetId": tab])
        // The browser acknowledges before the tab is gone from its target list.
        for _ in 0..<20 where try await pages(connection).contains(where: { $0.id == tab }) { try? await Task.sleep(for: .milliseconds(50)) }
        sessions[tab] = nil; cache = nil
        if current == tab { current = nil }
    }
}
