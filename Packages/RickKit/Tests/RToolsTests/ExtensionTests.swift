import CryptoKit
import Darwin
import Foundation
import os
import RChat
import Testing
@testable import RTools
@testable import RBrowser

/// What the extension's host does on the far end of the bridge socket: pairs, says hello, then answers each request line with `reply`.
private final class FakePeer: @unchecked Sendable {
    let fd: Int32
    /// Whether `fd` is still ours, so a late hangUp never shuts down a number another test's socket has reused.
    private let owned = OSAllocatedUnfairLock(initialState: true)
    init(directory: URL, token: String? = nil, browser: String = "chrome", reply: (@Sendable ([String: Any]) -> [String: Any]?)? = nil) throws {
        fd = try UnixSocket.connect(directory.appendingPathComponent(ExtensionBridge.socketName).path)
        let real = try String(contentsOf: directory.appendingPathComponent(ExtensionBridge.tokenName), encoding: .utf8)
        send(["token": token ?? real])
        send(["type": "hello", "browser": browser])
        let fd = fd, owned = owned
        Thread.detachNewThread {
            UnixSocket.lines(fd, limit: 1 << 20) { line in
                guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let answer = reply?(request) else { return reply != nil }
                var out = answer; out["id"] = request["id"]
                return UnixSocket.write(fd, (try! JSONSerialization.data(withJSONObject: out)) + [0x0A])
            }
            owned.withLock { if $0 { Darwin.close(fd); $0 = false } }
        }
    }
    func send(_ object: [String: Any]) { _ = UnixSocket.write(fd, (try! JSONSerialization.data(withJSONObject: object)) + [0x0A]) }
    func hangUp() { owned.withLock { if $0 { shutdown(fd, SHUT_RDWR) } } }
}

private func shortFolder() throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/rk" + UUID().uuidString.prefix(8).lowercased(), isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func waitUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<500 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
    return condition()
}

private func ok(_ result: Any) -> [String: Any] { ["ok": true, "result": result] }

@Test func theRouterPicksTheExtensionOnlyWhenConnectedAndAllowed() {
    #expect(BrowserRouter.eligible(connected: ["chrome"], allowed: ["chrome"])?.key == "chrome")
    #expect(BrowserRouter.eligible(connected: ["chrome"], allowed: [])?.key == nil)
    #expect(BrowserRouter.eligible(connected: [], allowed: ["chrome"])?.key == nil)
    #expect(BrowserRouter.eligible(connected: ["brave", "edge"], allowed: ["brave", "edge"])?.key == "edge")
    #expect(BrowserRouter.eligible(connected: ["edge"], allowed: ["brave"])?.key == nil)
}

@Test func aPeerWithTheWrongTokenIsRefusedAndOneWithTheRightTokenConnects() async throws {
    let folder = try shortFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let bridge = ExtensionBridge(directory: folder)
    try bridge.start()
    defer { bridge.stop() }
    let bad = try FakePeer(directory: folder, token: "not-the-token", browser: "edge")
    let good = try FakePeer(directory: folder, browser: "chrome")
    #expect(await waitUntil { bridge.connected == ["chrome"] })
    #expect(!bridge.connected.contains("edge"))
    bad.hangUp(); good.hangUp()
    #expect(await waitUntil { bridge.connected.isEmpty })
    let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(ExtensionBridge.tokenName).path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
}

@Test func eachBrowserMethodBecomesOneExtensionMessage() async throws {
    let folder = try shortFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let bridge = ExtensionBridge(directory: folder)
    try bridge.start()
    defer { bridge.stop() }
    let blanked = LockedBox(false)
    let peer = try FakePeer(directory: folder) { request in
        let page: [String: Any] = ["tab": "t7", "title": "Shop", "url": "https://shop.test/a"]
        switch request["op"] as? String {
        case "open": return ok(page)
        case "snapshot": return ok(page.merging(["lines": ["[e1] button \"Buy\""], "cut": true, "handoff": "payment"]) { $1 })
        case "element": return request["ref"] as? Int == 1 ? ok(["label": "Buy", "tag": "button", "type": "submit", "href": "", "submit": true, "host": "shop.test"]) : ["ok": false, "error": "That ref is out of date."]
        case "type": return ok(page.merging(["notes": [request["submit"] as? Bool == true ? "submitted" : "typed \(request["text"] as? String ?? "")"]]) { $1 })
        case "blank": blanked.set(true); return ok(["result": "Cleared."])
        case "tabs": return ok([["id": "t7", "title": "Shop", "url": "https://shop.test/a", "current": true]])
        case "wait": return ok(page.merging(["found": true]) { $1 })
        default: return ["ok": false, "error": "unexpected"]
        }
    }
    defer { peer.hangUp() }
    #expect(await waitUntil { bridge.connected == ["chrome"] })
    let browser = ExtensionBrowser(bridge: bridge, browser: "chrome", name: "Google Chrome")

    let opened = try await browser.open(URL(string: "https://shop.test/a")!, newTab: false)
    #expect(opened.tab == "t7" && opened.url == "https://shop.test/a" && opened.notes.first?.contains("Google Chrome") == true)
    let snapshot = try await browser.snapshot(fresh: true)
    #expect(snapshot.lines == ["[e1] button \"Buy\""] && snapshot.cut && snapshot.handoff == "payment")
    let element = try await browser.element("e1")
    #expect(element.label == "Buy" && element.submit && element.host == "shop.test")
    await #expect(throws: ChatError.self) { _ = try await browser.element("e2") }
    await #expect(throws: ChatError.self) { _ = try await browser.element("banana") }
    #expect(try await browser.type("e1", text: "hi", submit: false).notes == ["typed hi"])
    #expect(try await browser.type("e1", text: "hi", submit: true).notes == ["submitted"])
    #expect(try await browser.tabs() == [TabInfo(id: "t7", title: "Shop", url: "https://shop.test/a", current: true)])
    #expect(try await browser.wait(text: "x", seconds: 1).found)
    await browser.blank()
    #expect(blanked.get())
}

@MainActor @Test func theOwnWindowActionsRefuseOnTheExtensionPathBeforeAnyCardOrRequest() async throws {
    let folder = try shortFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let bridge = ExtensionBridge(directory: folder)
    try bridge.start()
    defer { bridge.stop() }
    let ops = OSAllocatedUnfairLock(initialState: [String]())
    let peer = try FakePeer(directory: folder) { request in let op = request["op"] as? String ?? ""; ops.withLock { $0.append(op) }; return ok([:]) }
    defer { peer.hangUp() }
    for _ in 0..<500 where bridge.connected != ["chrome"] { try await Task.sleep(for: .milliseconds(20)) }
    #expect(bridge.connected == ["chrome"])
    let h = Harness([.allowOnce])
    defer { h.cleanUp() }
    let extensionTool = BrowseTool(gate: h.gate, browser: ExtensionBrowser(bridge: bridge, browser: "chrome", name: "Google Chrome"), paths: h.paths)
    let router = BrowserRouter(chromium: ChromiumBrowser(root: h.root.appending(path: "browser"), wantsRealProfile: { false }), bridge: bridge, allowed: { ["chrome"] }, agree: { _ in })
    let routed = BrowseTool(gate: h.gate, browser: router, paths: h.paths)
    bridge.active = "chrome"
    for tool in [extensionTool, routed] {
        for action in [BrowseAction.screenshot, .hover, .rightClick, .doubleClick, .drag, .upload, .dialog] {
            do {
                _ = try await tool.call(arguments: .init(action: action, ref: "e1", target: "e2", path: "/tmp/x", accept: true))
                Issue.record("\(action) should be refused")
            } catch { #expect(error.localizedDescription.contains("This needs Rick's own browser window")) }
        }
    }
    let sent = ops.withLock { $0 }
    #expect(h.presenter.asked.isEmpty && sent.isEmpty)
    bridge.active = nil
    try await router.requireOwnWindow()
    #expect(await router.pendingDialog() == nil)
}

@Test func aSlowOrDroppedBrowserFailsTheCallInsteadOfHanging() async throws {
    let folder = try shortFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let bridge = ExtensionBridge(directory: folder)
    try bridge.start()
    defer { bridge.stop() }
    let peer = try FakePeer(directory: folder) { _ in nil }
    #expect(await waitUntil { bridge.connected == ["chrome"] })
    await #expect(throws: ChatError.self) { _ = try await bridge.request("chrome", "snapshot", timeout: .milliseconds(150)) }
    Task { try? await Task.sleep(for: .milliseconds(100)); peer.hangUp() }
    await #expect(throws: ChatError.self) { _ = try await bridge.request("chrome", "snapshot", timeout: .seconds(5)) }
    await #expect(throws: ChatError.self) { _ = try await bridge.request("edge", "snapshot") }
}

@Test func nativeMessagingFramesCarryANativeEndianLengthAndRefuseOversizeMessages() throws {
    var pipe: [Int32] = [0, 0]
    #expect(Darwin.pipe(&pipe) == 0)
    defer { pipe.forEach { Darwin.close($0) } }
    let body = Data(#"{"op":"tabs"}"#.utf8)
    let framed = ExtensionHost.frame(body)
    #expect(framed.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } == UInt32(body.count))
    _ = framed.withUnsafeBytes { Darwin.write(pipe[1], $0.baseAddress!, framed.count) }
    #expect(ExtensionHost.readFrame(pipe[0]) == .message(body))
    var huge = UInt32(ExtensionHost.maxFromBrowser + 1)
    _ = Darwin.write(pipe[1], &huge, 4)
    #expect(ExtensionHost.readFrame(pipe[0]) == .tooLarge)
    Darwin.close(pipe[1]); pipe[1] = -1
    #expect(ExtensionHost.readFrame(pipe[0]) == .closed)
}

@Test func theHostRelaysFramesToLinesAndLinesToFramesAndDropsMessagesTheBrowserCannotTake() throws {
    var toHost: [Int32] = [0, 0], fromHost: [Int32] = [0, 0], app: [Int32] = [0, 0]
    #expect(pipe(&toHost) == 0 && pipe(&fromHost) == 0 && socketpair(AF_UNIX, SOCK_STREAM, 0, &app) == 0)
    let result = LockedBox<Int32?>(nil)
    let finished = DispatchSemaphore(value: 0)
    let (input, output, socket) = (toHost[0], fromHost[1], app[0])
    Thread.detachNewThread { result.set(ExtensionHost.relay(input: input, output: output, socket: socket)); finished.signal() }

    let request = Data(#"{"id":1,"op":"tabs"}"#.utf8)
    let framed = ExtensionHost.frame(request)
    _ = framed.withUnsafeBytes { Darwin.write(toHost[1], $0.baseAddress!, framed.count) }
    var line = [UInt8](repeating: 0, count: 64)
    let n = read(app[1], &line, line.count)
    #expect(Data(line[..<n]) == request + [0x0A])

    let tooBig = Data(repeating: 0x61, count: ExtensionHost.maxToBrowser + 1) + [0x0A]
    #expect(UnixSocket.write(app[1], tooBig))
    #expect(UnixSocket.write(app[1], Data(#"{"id":1,"ok":true}"#.utf8) + [0x0A]))
    let reply = ExtensionHost.readFrame(fromHost[0])
    #expect(reply == .message(Data(#"{"id":1,"ok":true}"#.utf8)))

    Darwin.close(toHost[1])
    #expect(finished.wait(timeout: .now() + 5) == .success && result.get() == 0)
    [toHost[0], fromHost[0], fromHost[1], app[0], app[1]].forEach { Darwin.close($0) }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private var value: T; private let lock = NSLock()
    init(_ value: T) { self.value = value }
    func set(_ new: T) { lock.withLock { value = new } }
    func get() -> T { lock.withLock { value } }
}

@Test func theInstallerWritesTheHostManifestOnlyForInstalledBrowsersAndRemovesIt() throws {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "ext-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let apps = root.appending(path: "apps"), support = root.appending(path: "support")
    let chrome = apps.appending(path: "Google Chrome.app/Contents")
    try FileManager.default.createDirectory(at: chrome.appending(path: "MacOS"), withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.google.Chrome", "CFBundleExecutable": "Google Chrome"], format: .xml, options: 0).write(to: chrome.appending(path: "Info.plist"))
    let executable = chrome.appending(path: "MacOS/Google Chrome")
    try Data().write(to: executable)
    chmod(executable.path, 0o755)

    let helper = URL(fileURLWithPath: "/Applications/Rick.app/Contents/Helpers/rick")
    let installer = ExtensionInstaller(helper: helper, support: support, applications: [apps])
    #expect(try installer.install().map(\.key) == ["chrome"])
    let file = support.appending(path: "Google/Chrome/NativeMessagingHosts/com.katipally.rick.browser.json")
    let manifest = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(manifest["name"] as? String == "com.katipally.rick.browser" && manifest["type"] as? String == "stdio")
    #expect(manifest["path"] as? String == helper.path)
    #expect(manifest["allowed_origins"] as? [String] == ["chrome-extension://\(ExtensionInstaller.extensionID)/"])
    #expect(!FileManager.default.fileExists(atPath: support.appending(path: "Microsoft Edge").path))
    try installer.uninstall()
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func vivaldiAndArcGetTheirOwnManifestFolderAndAreNamedByTheAppThatRunsTheHost() throws {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "ext-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let apps = root.appending(path: "apps"), support = root.appending(path: "support")
    for (app, id) in [("Vivaldi", "com.vivaldi.Vivaldi"), ("Arc", "company.thebrowser.Browser"), ("Google Chrome Canary", "com.google.Chrome.canary")] {
        let contents = apps.appending(path: "\(app).app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
    }
    let installer = ExtensionInstaller(helper: URL(fileURLWithPath: "/Applications/Rick.app/Contents/Helpers/rick"), support: support, applications: [apps])
    #expect(try installer.install().map(\.key) == ["vivaldi", "arc"])
    #expect(FileManager.default.fileExists(atPath: support.appending(path: "Vivaldi/NativeMessagingHosts/com.katipally.rick.browser.json").path))
    #expect(FileManager.default.fileExists(atPath: support.appending(path: "Arc/User Data/NativeMessagingHosts/com.katipally.rick.browser.json").path))
    try installer.uninstall()
    #expect(!installer.isInstalled(ExtensionTarget.all.first { $0.key == "arc" }!))
    #expect(ExtensionTarget.running(at: "/Applications/Arc.app/Contents/MacOS/Arc")?.key == "arc")
    #expect(ExtensionTarget.running(at: "/Applications/Vivaldi.app/Contents/MacOS/Vivaldi")?.key == "vivaldi")
    #expect(ExtensionTarget.running(at: "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary") == nil)
    #expect(BrowserRouter.eligible(connected: ["arc", "vivaldi"], allowed: ["arc", "vivaldi"])?.key == "vivaldi")
}

@Test func theShippedExtensionKeepsItsPinnedIdAndTheSnapshotScriptItMirrors() throws {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let manifest = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: repo.appending(path: "Extension/manifest.json"))) as? [String: Any])
    #expect(manifest["manifest_version"] as? Int == 3)
    #expect(manifest["optional_permissions"] == nil && !(manifest["permissions"] as? [String] ?? []).contains("debugger"))
    let key = try #require(Data(base64Encoded: manifest["key"] as? String ?? ""))
    let id = String(SHA256.hash(data: key).prefix(16).map { String(format: "%02x", $0) }.joined().map { Character(UnicodeScalar(UInt8(ascii: "a") + UInt8(String($0), radix: 16)!)) })
    #expect(id == ExtensionInstaller.extensionID)
    let content = try String(contentsOf: repo.appending(path: "Extension/content.js"), encoding: .utf8)
    let library = BrowserScript.library.split(separator: "\n", omittingEmptySubsequences: false).map { $0.hasPrefix("    ") ? String($0.dropFirst(4)) : String($0) }
    for line in library where !line.trimmingCharacters(in: .whitespaces).isEmpty { #expect(content.contains(line.trimmingCharacters(in: .whitespaces)), "\(line)") }
}
