import Foundation
import RBrowser
import RChat

/// The user's own signed-in browser, driven through Rick's extension. Each method is one message to it; the extension keeps its tabs in a "Rick" tab group.
struct ExtensionBrowser: BrowserDriving {
    let bridge: ExtensionBridge
    let browser: String
    let name: String

    private func call(_ op: String, _ args: [String: JSONValue] = [:], timeout: Duration = .seconds(20)) async throws -> JSONValue {
        do { return try await bridge.request(browser, op, args, timeout: timeout) } catch let error as ChatError {
            throw ChatError.invalidRequest(error.localizedDescription + " Use close to go back to Rick's own browser.")
        }
    }

    private func ref(_ text: String) throws -> JSONValue {
        guard let match = text.trimmingCharacters(in: .whitespaces).wholeMatch(of: /e(\d{1,5})/) else { throw ChatError.invalidRequest("Use a ref such as e12 from the latest read.") }
        return .number(Double(match.1)!)
    }

    private func state(_ value: JSONValue) -> PageState {
        PageState(tab: value["tab"]?.string ?? "t0", title: value["title"]?.string ?? "", url: value["url"]?.string ?? "", notes: value["notes"]?.array?.compactMap(\.string) ?? [])
    }

    func open(_ url: URL, newTab: Bool) async throws -> PageState {
        if let host = url.host(percentEncoded: false)?.lowercased(), let reason = await NavigationJudge.judge?(host) { throw ChatError.invalidRequest(reason) }
        var page = state(try await call("open", ["url": .string(url.absoluteString), "newTab": .bool(newTab)], timeout: .seconds(35)))
        page.notes.insert("Using your own \(name), in its Rick tab group, with your sign-ins.", at: 0)
        return page
    }

    func snapshot(fresh: Bool) async throws -> PageSnapshot {
        let page = try await call("snapshot")
        return PageSnapshot(state: state(page), lines: page["lines"]?.array?.compactMap(\.string) ?? [], handoff: page["handoff"]?.string, cut: page["cut"] == .bool(true), capped: Int(page["capped"]?.double ?? 0))
    }

    func element(_ ref: String) async throws -> ElementInfo {
        let e = try await call("element", ["ref": self.ref(ref)])
        return ElementInfo(label: e["label"]?.string ?? "", tag: e["tag"]?.string ?? "", type: e["type"]?.string ?? "", href: e["href"]?.string ?? "",
                           submit: e["submit"] == .bool(true), secret: e["secret"] == .bool(true), formPassword: e["formPassword"] == .bool(true),
                           handoff: e["handoff"]?.string, host: e["host"]?.string ?? "", text: e["text"]?.string ?? "", formSubmits: e["formSubmits"]?.string ?? "")
    }

    func click(_ ref: String) async throws -> PageState { state(try await call("click", ["ref": self.ref(ref)], timeout: .seconds(30))) }

    func type(_ ref: String, text: String, submit: Bool) async throws -> PageState {
        state(try await call("type", ["ref": self.ref(ref), "text": .string(text), "submit": .bool(submit)], timeout: .seconds(30)))
    }

    func select(_ ref: String, option: String) async throws -> PageState {
        state(try await call("select", ["ref": self.ref(ref), "option": .string(option)]))
    }

    func scroll(_ direction: String) async throws -> String { try await call("scroll", ["direction": .string(direction)])["result"]?.string ?? "" }

    func wait(text: String?, seconds: Double) async throws -> (found: Bool, state: PageState) {
        let result = try await call("wait", ["text": text.map(JSONValue.string) ?? .null, "seconds": .number(min(max(seconds, 0), 15))], timeout: .seconds(25))
        return (result["found"] == .bool(true), state(result))
    }

    func tabs() async throws -> [TabInfo] {
        try await call("tabs").array?.map { TabInfo(id: $0["id"]?.string ?? "", title: $0["title"]?.string ?? "", url: $0["url"]?.string ?? "", current: $0["current"] == .bool(true)) } ?? []
    }

    func switchTab(_ id: String) async throws -> PageState { state(try await call("switchTab", ["tab": .string(id)])) }
    func closeTab(_ id: String) async throws { _ = try await call("closeTab", ["tab": .string(id)]) }

    func blank() async { _ = try? await call("blank") }

    func requireOwnWindow() async throws { throw Self.ownWindowOnly }

    func close() async {
        _ = try? await bridge.request(browser, "close", timeout: .seconds(10))
        bridge.active = nil
    }
}

/// Chooses the route for `browse`, never the model: the user's own browser when its extension is connected and allowed, else Rick's own.
/// A session that began in the user's browser stays there until `close`; if the link drops, calls fail instead of moving to another browser.
struct BrowserRouter: BrowserDriving {
    let chromium: ChromiumBrowser
    let bridge: ExtensionBridge
    let allowed: @Sendable () async -> Set<String>
    let agree: @Sendable (String) async throws -> Void

    static func eligible(connected: Set<String>, allowed: Set<String>) -> ExtensionTarget? {
        ExtensionTarget.all.first { connected.contains($0.key) && allowed.contains($0.key) }
    }

    private func driver(opening: Bool = false) async throws -> any BrowserDriving {
        let allowed = await allowed()
        if let key = bridge.active, let target = ExtensionTarget.all.first(where: { $0.key == key }) {
            guard bridge.connected.contains(key), allowed.contains(key) else {
                throw ChatError.invalidRequest("Your \(target.name) disconnected from Rick or is no longer allowed, so the page is out of reach. Use close, then open to start again.")
            }
            return ExtensionBrowser(bridge: bridge, browser: key, name: target.name)
        }
        guard opening, let target = Self.eligible(connected: bridge.connected, allowed: allowed) else { return chromium }
        if bridge.firstUse(target.key) {
            do { try await agree("Let Rick browse in your own \(target.name), signed in as you, in a tab group named Rick.") } catch { bridge.forget(target.key); throw error }
        }
        return ExtensionBrowser(bridge: bridge, browser: target.key, name: target.name)
    }

    func open(_ url: URL, newTab: Bool) async throws -> PageState {
        let route = try await driver(opening: true)
        let page = try await route.open(url, newTab: newTab)
        if let route = route as? ExtensionBrowser { bridge.active = route.browser }
        return page
    }
    func snapshot(fresh: Bool) async throws -> PageSnapshot { try await driver().snapshot(fresh: fresh) }
    func element(_ ref: String) async throws -> ElementInfo { try await driver().element(ref) }
    func click(_ ref: String) async throws -> PageState { try await driver().click(ref) }
    func type(_ ref: String, text: String, submit: Bool) async throws -> PageState { try await driver().type(ref, text: text, submit: submit) }
    func select(_ ref: String, option: String) async throws -> PageState { try await driver().select(ref, option: option) }
    func scroll(_ direction: String) async throws -> String { try await driver().scroll(direction) }
    func wait(text: String?, seconds: Double) async throws -> (found: Bool, state: PageState) { try await driver().wait(text: text, seconds: seconds) }
    func tabs() async throws -> [TabInfo] { try await driver().tabs() }
    func switchTab(_ id: String) async throws -> PageState { try await driver().switchTab(id) }
    func closeTab(_ id: String) async throws { try await driver().closeTab(id) }
    func requireOwnWindow() async throws { try await driver().requireOwnWindow() }
    func screenshot() async throws -> Data { try await driver().screenshot() }
    func hover(_ ref: String) async throws -> PageState { try await driver().hover(ref) }
    func rightClick(_ ref: String) async throws -> PageState { try await driver().rightClick(ref) }
    func doubleClick(_ ref: String) async throws -> PageState { try await driver().doubleClick(ref) }
    func drag(_ ref: String, to target: String) async throws -> PageState { try await driver().drag(ref, to: target) }
    func upload(_ ref: String, file: URL) async throws -> PageState { try await driver().upload(ref, file: file) }
    func pendingDialog() async -> DialogInfo? { guard let route = try? await driver() else { return nil }; return await route.pendingDialog() }
    func answerDialog(accept: Bool, text: String?) async throws -> PageState { try await driver().answerDialog(accept: accept, text: text) }

    func blank() async { if let route = try? await driver() { await route.blank() } }

    func close() async {
        if bridge.active != nil, let key = bridge.active, let target = ExtensionTarget.all.first(where: { $0.key == key }) {
            await ExtensionBrowser(bridge: bridge, browser: key, name: target.name).close()
        }
        bridge.active = nil
        await chromium.close()
    }
}
