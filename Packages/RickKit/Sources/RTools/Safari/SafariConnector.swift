// The approach (AppleScript `do JavaScript` only in tabs the agent opened, found again by a marker in `window.name`,
// refusing to act when the marker is gone) follows safari-mcp (https://github.com/achiya-automation/safari-mcp, MIT).
// No code is copied from it.

import AppKit
import ApplicationServices
import Foundation
import os

/// The owner's own Safari, driven through Apple Events, only in tabs Rick opened itself.
/// Each such tab carries a marker in `window.name` (and in `window.__rickTab`, which survives a page that takes `window.name` over), and every script checks it in the same `do JavaScript` that acts, so a tab that is not Rick's is never touched.
/// A tab whose marker is gone is looked for once in its window and otherwise dropped: Rick refuses rather than fall back to the person's front tab.
public final class SafariConnector: @unchecked Sendable {
    public static let bundleID = "com.apple.Safari"
    /// Posted when Safari refuses `do JavaScript` because "Allow JavaScript from Apple Events" is off, so the app can show the person how to turn it on.
    public static let javaScriptNeeded = Notification.Name("RickSafariJavaScriptNeeded")

    public struct Page: Sendable, Equatable {
        public let tab: String, title: String, url: String
    }

    public enum Failure: Error, Equatable, LocalizedError {
        case notGranted, javaScriptOff, notAnswering, lost
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .notGranted: "macOS has not allowed Rick to control Safari."
            case .javaScriptOff: "Safari's \"Allow JavaScript from Apple Events\" is off."
            case .notAnswering: "Safari did not answer in time; a dialog may be open in it."
            case .lost: "Rick lost track of its Safari tab (it was closed, moved to another window, or the person opened or closed tabs while a page loaded), so it did nothing. Open the page again with open."
            case .failed(let reason): reason
            }
        }

        init(_ info: NSDictionary?) {
            let number = info?[NSAppleScript.errorNumber] as? Int ?? 0, message = info?[NSAppleScript.errorMessage] as? String ?? ""
            if message.localizedCaseInsensitiveContains("JavaScript from Apple Events") { self = .javaScriptOff; return }
            switch number {
            case -1743, -1744: self = .notGranted
            case -1712: self = .notAnswering
            // Invalid index, no such object, Safari quit or the connection went away: the tab Rick tracked is not where it was.
            case -1719, -1728, -600, -609: self = .lost
            default: self = .failed(message.isEmpty ? "Safari refused the script (error \(number))." : message)
            }
        }
    }

    /// Whether the `safari` tool is offered: the `safari_connector` setting, kept current by the app.
    public var enabled: Bool {
        get { on.withLock { $0 } }
        set { on.withLock { $0 = newValue } }
    }

    /// What Safari last said about "Allow JavaScript from Apple Events": nil until Rick has run a script in one of its tabs.
    public var javaScriptAllowed: Bool? { state.withLock { $0.javaScript } }

    private struct Tab: Sendable {
        let id: String, marker: String
        var window: Int, index: Int
        /// Tabs in its window when Rick last proved it, and until when a load Rick started may still clear its marker.
        var count: Int, claimUntil: Date?
    }

    private struct State {
        var tabs: [Tab] = []
        var current: String?
        var opened = 0
        var javaScript: Bool?
    }

    private let on: OSAllocatedUnfairLock<Bool>
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let session = String(UUID().uuidString.filter(\.isHexDigit).prefix(8))
    /// Safari answers Apple Events one at a time, and a compiled script is not shared between threads, so every script runs on this queue.
    private let queue = DispatchQueue(label: "com.katipally.rick.safari")
    /// Touched only on `queue`.
    private var compiled: [Template: NSAppleScript] = [:]

    /// Enough for a task across a few sites, and a cap so a loop cannot fill the person's window.
    static let tabLimit = 8
    /// How long a load Rick started may take to clear the marker and still be claimed back at the same place.
    static let claimWindow: TimeInterval = 30
    static let settleInterval = Duration.milliseconds(300), settleLooks = 30
    static let asyncInterval = Duration.milliseconds(150), asyncLooks = 60
    static let lostReply = "RICK_LOST", errorReply = "RICK_ERROR "

    public init(enabled: Bool = false) { on = OSAllocatedUnfairLock(initialState: enabled) }

    // MARK: Actions

    /// Opens `url` in a new tab of Safari's front window, or in Rick's tab `id`, and waits for it to load. `show` brings the tab forward for the person; Rick's own opens stay in the background.
    public func open(_ url: URL, in id: String? = nil, show: Bool = false) async throws -> Page {
        if let id {
            return try await proven(id) { tab in
                let reply = try await send(.navigate, [.int(tab.window), .int(tab.index), .text(Self.check(tab.marker)), .text(url.absoluteString)])
                guard let count = reply.first.flatMap(Int.init), count > 0 else { throw Failure.lost }
                return try await settle(claimed(tab, count: count))
            }
        }
        let (tabID, marker): (String, String) = try state.withLock { s in
            guard s.tabs.count < Self.tabLimit else { throw Failure.failed("Rick already has \(Self.tabLimit) Safari tabs open. Close one first.") }
            s.opened += 1
            return ("s\(s.opened)", "RICK_\(session)_\(s.opened)")
        }
        let reply = try await send(.open, [.text(url.absoluteString), .int(show ? 1 : 0)])
        guard reply.count == 3, let window = Int(reply[0]), let index = Int(reply[1]), let count = Int(reply[2]) else { throw Failure.failed("Safari did not say where it opened the page.") }
        let tab = Tab(id: tabID, marker: marker, window: window, index: index, count: count, claimUntil: Date.now.addingTimeInterval(Self.claimWindow))
        state.withLock { $0.tabs.append(tab); $0.current = tabID }
        return try await settle(tab)
    }

    /// Runs `body`, the statements of a JavaScript function that returns a string, in Rick's tab `id` (the last one used when nil).
    public func run(_ body: String, in id: String? = nil) async throws -> (tab: String, value: String) {
        try await proven(id) { tab in try await (tab.id, exec(tab, Self.guarded(body, marker: tab.marker)).value) }
    }

    /// `run` for an action that may load a page (a click, a submit): its result, then the page once it has loaded.
    public func act(_ body: String, in id: String? = nil) async throws -> (value: String, page: Page) {
        let (tab, reply) = try await proven(id) { tab in try await (tab, exec(tab, Self.guarded(body, marker: tab.marker))) }
        return (reply.value, try await settle(claimed(tab, count: reply.count)))
    }

    /// Runs `body`, the statements of an async JavaScript function that returns a string, in Rick's tab `id`. `do JavaScript` cannot wait for a promise, so the result is left in a `window.__rick` slot that short reads poll.
    /// A page that loads another page loses the slot, which fails like a page that never answers.
    public func runAsync(_ body: String, in id: String? = nil) async throws -> (tab: String, value: String) {
        let slot = "r" + UUID().uuidString.filter(\.isHexDigit).prefix(12)
        let tab = try await run("var s=window.__rick||(window.__rick={});s['\(slot)']=null;(async function(){\(body)})().then(function(v){s['\(slot)']={v:String(v)};},function(e){s['\(slot)']={e:String(e&&e.message||e)};});return '';", in: id).tab
        for _ in 0..<Self.asyncLooks {
            try await Task.sleep(for: Self.asyncInterval)
            let reply = try await run("var s=window.__rick,r=s&&s['\(slot)'];if(!r)return '';delete s['\(slot)'];return JSON.stringify(r);", in: tab).value
            guard !reply.isEmpty else { continue }
            let landed = try JSONDecoder().decode([String: String].self, from: Data(reply.utf8))
            if let value = landed["v"] { return (tab, value) }
            throw Failure.failed("The page's script failed: \(landed["e"] ?? "no reason given").")
        }
        throw Failure.failed("The page did not answer in time, or it moved on while Rick read it. Read it again.")
    }

    /// Rick's tabs that are still where it left them, with their pages. A tab that cannot be found is dropped. O(tabs).
    public func tabs() async throws -> [Page] {
        var pages: [Page] = []
        for id in state.withLock({ $0.tabs.map(\.id) }) {
            do { pages.append(try await page(id)) } catch Failure.lost { continue }
        }
        return pages
    }

    /// Closes Rick's tab `id` (the last one used when nil) and returns its id.
    public func close(_ id: String? = nil) async throws -> String {
        let closed = try await proven(id) { tab in
            guard try await send(.close, [.int(tab.window), .int(tab.index), .text(Self.check(tab.marker))]).first == "1" else { throw Failure.lost }
            return tab.id
        }
        forget(closed)
        return closed
    }

    /// The current page of Rick's tab `id`.
    public func page(_ id: String? = nil) async throws -> Page {
        let (tab, value) = try await run(Self.pageInfo, in: id)
        return Self.page(tab, value)
    }

    // MARK: Tracking

    private func tracked(_ id: String?) throws -> Tab {
        try state.withLock { s in
            guard let wanted = id ?? s.current else { throw Failure.failed("Rick has no Safari tab open. Use open first.") }
            guard let tab = s.tabs.first(where: { $0.id == wanted }) else { throw Failure.failed("Rick has no Safari tab \(wanted). Use tabs to list its tabs.") }
            s.current = wanted
            return tab
        }
    }

    private func remember(_ tab: Tab) { state.withLock { s in if let i = s.tabs.firstIndex(where: { $0.id == tab.id }) { s.tabs[i] = tab } } }

    private func forget(_ id: String) { state.withLock { s in s.tabs.removeAll { $0.id == id }; if s.current == id { s.current = s.tabs.last?.id } } }

    /// `tab` marked as just changed by Rick: a load it started may clear the marker during `claimWindow`.
    private func claimed(_ tab: Tab, count: Int) -> Tab {
        var tab = tab
        tab.count = count
        tab.claimUntil = Date.now.addingTimeInterval(Self.claimWindow)
        remember(tab)
        return tab
    }

    /// Runs `attempt` on Rick's tab `id`. When the marker is not where the tab was: a load Rick started moments ago may have cleared it, so the same place is claimed back while its window holds the same tabs;
    /// otherwise the tab is looked for by its marker in its window. A tab found neither way is dropped and the call fails. O(tabs in that window) when the tab moved.
    private func proven<T>(_ id: String?, _ attempt: (Tab) async throws -> T) async throws -> T {
        let tab = try tracked(id)
        do { return try await attempt(tab) } catch Failure.lost {}
        var found = tab
        if !(await reclaim(tab)) {
            guard let index = (try? await send(.locate, [.int(tab.window), .text(Self.check(tab.marker))]))?.first.flatMap(Int.init), index > 0 else {
                forget(tab.id)
                throw Failure.lost
            }
            found.index = index
            remember(found)
        }
        do { return try await attempt(found) } catch Failure.lost { forget(tab.id); throw Failure.lost }
    }

    /// Stamps the marker back where `tab` was, while a load Rick started there may still be clearing it and its window holds the same tabs.
    private func reclaim(_ tab: Tab) async -> Bool {
        guard let until = tab.claimUntil, until > .now else { return false }
        return (try? await exec(tab, Self.stamp(tab.marker), expecting: tab.count)) != nil
    }

    /// Waits for a load in `tab` to finish, stamping the marker at each look, because Safari clears `window.name` when a page loads from another site.
    /// Only the place the tab was proven at is stamped, and only while its window holds the same number of tabs, so a tab the person opened or moved is never claimed.
    private func settle(_ tab: Tab) async throws -> Page {
        var last = ""
        for look in 0..<Self.settleLooks {
            try await Task.sleep(for: Self.settleInterval)
            let reply: String
            do { reply = try await exec(tab, Self.stamp(tab.marker), expecting: tab.count).value } catch Failure.lost where look > 0 { break }
            let parts = reply.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.first == "complete", parts.count > 1, !parts[1].hasPrefix("about:"), reply == last { break }
            last = reply
        }
        return try await page(tab.id)
    }

    private func exec(_ tab: Tab, _ js: String, expecting count: Int = 0) async throws -> (count: Int, value: String) {
        let reply = try await send(.run, [.int(tab.window), .int(tab.index), .int(count), .text(js)])
        guard reply.count == 2, let tabs = Int(reply[0]), reply[1] != Self.lostReply else { throw Failure.lost }
        if reply[1].hasPrefix(Self.errorReply) { throw Failure.failed("The page's script failed: \(reply[1].dropFirst(Self.errorReply.count))") }
        return (tabs, reply[1])
    }

    // MARK: Page JavaScript

    /// `body` run only in the tab carrying `marker`; anywhere else the answer is `lostReply`. A script error comes back after `errorReply`.
    static func guarded(_ body: String, marker: String) -> String {
        "(function(){if(window.name!=='\(marker)'&&window.__rickTab!=='\(marker)')return '\(lostReply)';window.__rickTab='\(marker)';try{return String((function(){\(body)})());}catch(e){return '\(errorReply)'+String(e&&e.message||e);}})()"
    }

    /// "1" when the page carries `marker`.
    static func check(_ marker: String) -> String {
        "(function(){try{return window.name==='\(marker)'||window.__rickTab==='\(marker)'?'1':'0'}catch(e){return '0'}})()"
    }

    /// Claims the page for `marker` unless another Rick session's marker is on it, and answers its load state, address and title.
    static func stamp(_ marker: String) -> String {
        "(function(){var n=String(window.name);if(n!=='\(marker)'&&window.__rickTab!=='\(marker)'&&n.indexOf('RICK_')===0)return '\(lostReply)';window.name='\(marker)';window.__rickTab='\(marker)';\(pageInfo)})()"
    }

    static let pageInfo = "return document.readyState+'\\n'+location.href+'\\n'+document.title;"

    static func page(_ tab: String, _ info: String) -> Page {
        let parts = info.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        return Page(tab: tab, title: parts.count > 2 ? parts[2] : "", url: parts.count > 1 ? parts[1] : "")
    }

    // MARK: Apple Events

    enum Argument: Sendable {
        case int(Int), text(String)
        var descriptor: NSAppleEventDescriptor {
            switch self {
            case .int(let value): NSAppleEventDescriptor(int32: Int32(clamping: value))
            case .text(let value): NSAppleEventDescriptor(string: value)
            }
        }
    }

    /// One compiled script per template, each a handler `act` that takes its arguments as values, so a page script or an address is never spliced into AppleScript source.
    /// Every one waits at most 10 seconds for Safari (AppleScript error -1712 past that).
    enum Template {
        case open, navigate, run, locate, close

        var source: String {
            let body = switch self {
            case .open: """
                on act(u, s)
                \ttry
                \t\tset w to window 1
                \t\ttell w to set t to make new tab at end of tabs with properties {URL:u}
                \t\tif s is 1 then set current tab of w to t
                \t\treturn {id of w, index of t, count of tabs of w}
                \tend try
                \tmake new document with properties {URL:u}
                \treturn {id of window 1, 1, 1}
                end act
                """
            case .navigate: """
                on act(w, i, check, u)
                \tset t to tab i of window id w
                \tif (do JavaScript check in t) is not "1" then return {0}
                \tset URL of t to u
                \treturn {count of tabs of window id w}
                end act
                """
            case .run: """
                on act(w, i, n, code)
                \tset c to count of tabs of window id w
                \tif n > 0 and c is not n then return {c, "\(SafariConnector.lostReply)"}
                \treturn {c, (do JavaScript code in tab i of window id w)}
                end act
                """
            case .locate: """
                on act(w, check)
                \tset ts to tabs of window id w
                \trepeat with k from 1 to count of ts
                \t\ttry
                \t\t\tif (do JavaScript check in item k of ts) is "1" then return {k}
                \t\tend try
                \tend repeat
                \treturn {0}
                end act
                """
            case .close: """
                on act(w, i, check)
                \tset t to tab i of window id w
                \tif (do JavaScript check in t) is not "1" then return {"0"}
                \tclose t
                \treturn {"1"}
                end act
                """
            }
            // The handler's statements sit inside one tell and one timeout, so each template names Safari once and never waits on it forever.
            let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            return ([lines[0], "\ttell application id \"\(SafariConnector.bundleID)\"", "\t\twith timeout of 10 seconds"] + lines.dropFirst().dropLast().map { "\t\t" + $0 }
                    + ["\t\tend timeout", "\tend tell", lines[lines.count - 1]]).joined(separator: "\n")
        }

        /// Whether the template runs page JavaScript, so its success says "Allow JavaScript from Apple Events" is on.
        var runsJavaScript: Bool { self != .open }
    }

    // OpenScripting's kASAppleScriptSuite ('ascr'), kASSubroutineEvent ('psbr') and keyASSubroutineName ('snam'), written out so this module need not import Carbon.
    private static let scriptSuite = AEEventClass(0x6173_6372), subroutineEvent = AEEventID(0x7073_6272), subroutineName = AEKeyword(0x736E_616D)

    /// Runs `template` with `arguments` and returns its result as text: each item of a list, else the one value. Never sends an Apple Event Rick has no grant for, since that would raise the macOS prompt mid-task.
    private func send(_ template: Template, _ arguments: [Argument]) async throws -> [String] {
        guard AutomationConsent.isGranted(Self.bundleID) else { throw Failure.notGranted }
        do {
            let reply = try await withCheckedThrowingContinuation { (done: CheckedContinuation<[String], any Error>) in
                queue.async { done.resume(with: Result { try self.execute(template, arguments) }) }
            }
            if template.runsJavaScript { state.withLock { $0.javaScript = true } }
            return reply
        } catch Failure.javaScriptOff {
            state.withLock { $0.javaScript = false }
            Task { @MainActor in NotificationCenter.default.post(name: Self.javaScriptNeeded, object: nil) }
            throw Failure.javaScriptOff
        }
    }

    /// On `queue` only.
    private func execute(_ template: Template, _ arguments: [Argument]) throws -> [String] {
        var info: NSDictionary?
        let script: NSAppleScript
        if let ready = compiled[template] { script = ready } else {
            guard let fresh = NSAppleScript(source: template.source), fresh.compileAndReturnError(&info) else { throw Failure(info) }
            compiled[template] = fresh
            script = fresh
        }
        let event = NSAppleEventDescriptor.appleEvent(withEventClass: Self.scriptSuite, eventID: Self.subroutineEvent, targetDescriptor: NSAppleEventDescriptor.currentProcess(),
                                                      returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: "act"), forKeyword: Self.subroutineName)
        let list = NSAppleEventDescriptor.list()
        for (index, argument) in arguments.enumerated() { list.insert(argument.descriptor, at: index + 1) }
        event.setParam(list, forKeyword: AEKeyword(keyDirectObject))
        let result = script.executeAppleEvent(event, error: &info)
        if info != nil { throw Failure(info) }
        guard result.descriptorType == DescType(typeAEList) else { return [result.stringValue ?? ""] }
        return result.numberOfItems == 0 ? [] : (1...result.numberOfItems).map { result.atIndex($0)?.stringValue ?? "" }
    }
}
