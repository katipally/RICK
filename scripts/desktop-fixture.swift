// Disposable native app for opt-in desktop-driver verification. It never opens
// user files or sends network requests. State is written only to /tmp.
import AppKit

@MainActor
final class FixtureWindow: NSWindow {
    var record: ((NSEvent) -> Void)?
    override func sendEvent(_ event: NSEvent) { record?(event); super.sendEvent(event) }
}

@MainActor
final class Fixture: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    private let sentinel = Bundle.main.bundleIdentifier == "com.katipally.rick.focus-fixture"
    var window: NSWindow!
    let input = NSTextField(frame: NSRect(x: 80, y: 320, width: 400, height: 32))
    let result = NSTextField(labelWithString: "Clicks: 0")
    var clicks = 0
    var rightClicks = 0
    var doubleClicks = 0
    var dragEvents = 0
    var scrollEvents = 0
    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editItem.submenu = edit
        menu.addItem(editItem)
        NSApp.mainMenu = menu
        let fixtureWindow = FixtureWindow(contentRect: NSRect(x: 180, y: 180, width: 640, height: 480),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window = fixtureWindow
        // Test-only windows stay on the current Space even when restoring the
        // previous app switches Spaces. Production window eligibility is unchanged.
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        fixtureWindow.record = { [weak self] event in
            guard let self else { return }
            if event.type == .rightMouseDown { rightClicks += 1 }
            if event.type == .leftMouseDown && event.clickCount == 2 { doubleClicks += 1 }
            if event.type == .leftMouseDragged { dragEvents += 1 }
            if event.type == .scrollWheel { scrollEvents += 1 }
            save()
        }
        window.title = sentinel ? "Rick Focus Fixture" : "Rick Desktop Fixture"
        window.isReleasedWhenClosed = false
        let title = NSTextField(labelWithString: "Rick Desktop Fixture")
        title.font = .systemFont(ofSize: 26, weight: .bold)
        title.frame = NSRect(x: 80, y: 400, width: 480, height: 44)
        input.placeholderString = "Type fixture text here"
        input.setAccessibilityLabel("Fixture input")
        input.delegate = self
        let button = NSButton(frame: NSRect(x: 80, y: 260, width: 160, height: 36))
        button.title = "Apply fixture"
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(apply)
        result.frame = NSRect(x: 80, y: 205, width: 480, height: 36)
        for view in [title, input, button, result] { window.contentView?.addSubview(view) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        save()
    }
    @objc func apply() { clicks += 1; result.stringValue = "Clicks: \(clicks)"; save() }
    func controlTextDidChange(_ notification: Notification) { save() }
    func save() {
        let state: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier, "text": input.stringValue, "clicks": clicks, "rightClicks": rightClicks,
                                  "doubleClicks": doubleClicks, "dragEvents": dragEvents, "scrollEvents": scrollEvents]
        if let data = try? JSONSerialization.data(withJSONObject: state) {
            try? data.write(to: URL(fileURLWithPath: sentinel ? "/tmp/rick-focus-fixture-state.json" : "/tmp/rick-desktop-fixture-state.json"), options: .atomic)
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main struct FixtureApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let fixture = Fixture()
        app.delegate = fixture
        app.setActivationPolicy(.regular)
        app.run()
    }
}
