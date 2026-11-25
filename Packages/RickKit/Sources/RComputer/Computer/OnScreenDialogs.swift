import AppKit
import ApplicationServices
import Foundation
import os
import RChat

/// Dialogs, sheets and alerts showing on screen from any process, including background agents such as System Events, SecurityAgent and UserNotificationCenter, which are never the front app.
/// Read from accessibility: title, message text and button names only, never a field's value, and a sensitive app is skipped.
enum OnScreenDialogs {
    static let appLimit = 5, lineLimit = 3, partLimit = 6, depthLimit = 4, nodeLimit = 120, seconds = 1.0, coldSeconds = 2.5, minSide: CGFloat = 60
    /// The one sensitive app whose dialogs are listed, by title and button names only: a password prompt that is up is something to know about, never to read.
    static let authorizationAgent = "com.apple.securityagent"
    static let subroles: Set<String> = ["AXDialog", "AXSystemDialog", "AXSheet"]

    /// Apps already read once. A cold app builds its accessibility tree on the first read, so it gets `coldSeconds`.
    private static let warmed = OSAllocatedUnfairLock(initialState: Set<pid_t>())

    /// One line per dialog, topmost app first. O(windows log windows) for the candidates, then at most `appLimit` apps read concurrently, each with its own budget and `nodeLimit` nodes per dialog, so one slow app never costs another its answer.
    /// An app that times out or shows no readable windows still yields one line per panel-level window from the window list, so a dialog is never silently dropped. Empty without Accessibility.
    static func read(ownPID: pid_t) async -> [String] {
        guard ComputerPermissions.current.accessibility else { return [] }
        let candidates = candidates(in: WindowCatalog.all(onScreenOnly: true), ownPID: ownPID, isWorkApp: { NSRunningApplication(processIdentifier: $0).map(ScreenContextMonitor.isWorkApp) ?? false })
            .sorted { $0.zIndex > $1.zIndex }
        let pids = candidates.reduce(into: [pid_t]()) { if !$0.contains($1.pid) { $0.append($1.pid) } }.prefix(appLimit)
        let lines = await withTaskGroup(of: (Int, [String]).self) { group in
            for (rank, pid) in pids.enumerated() {
                guard let app = NSRunningApplication(processIdentifier: pid) else { continue }
                let sensitive = SensitiveApps.covers(bundleID: app.bundleIdentifier ?? "", name: app.localizedName ?? "")
                guard !sensitive || app.bundleIdentifier == authorizationAgent else { continue }
                let mine = candidates.filter { $0.pid == pid }, name = app.localizedName ?? ""
                let budget = warmed.withLock { $0.contains(pid) } ? seconds : coldSeconds
                group.addTask {
                    let read = (try? await bounded(budget) { () -> [String]? in
                        let windows = SystemComputerAX().application(pid: pid).elements(kAXWindowsAttribute)
                        guard !windows.isEmpty else { return nil }
                        return windows.compactMap { window in
                            let node = window.node()
                            guard let frame = node.frame, mine.contains(where: { matches($0.bounds, frame) }), isDialog(node, window) else { return nil }
                            return describe(app: name, window: window, node: node, titleAndButtonsOnly: sensitive)
                        }
                    }) ?? nil
                    if read != nil { warmed.withLock { _ = $0.insert(pid) } }
                    return (rank, read ?? mine.filter { WindowCatalog.isPanelLayer($0.layer) }.map { unread($0, app: name) })
                }
            }
            return await group.reduce(into: [(Int, [String])]()) { $0.append($1) }
        }
        return Array(lines.sorted { $0.0 < $1.0 }.flatMap(\.1).prefix(lineLimit))
    }

    private static func unread(_ window: WindowRecord, app: String) -> String {
        let title = FrontSnapshot.clip(window.title, 120).map { " titled " + JSONValue.string($0).json } ?? ""
        return "A window from \(app.isEmpty ? window.appName : app) is on screen\(title); its contents could not be read"
    }

    /// Visible, opaque, dialog-sized windows of other processes: floating, modal and alert panels of any app, and ordinary windows of apps that are not work apps. Rick's own windows, tooltips, menus and the Dock stay out.
    static func candidates(in records: [WindowRecord], ownPID: pid_t, isWorkApp: (pid_t) -> Bool) -> [WindowRecord] {
        records.filter {
            $0.pid != ownPID && $0.isOnScreen && $0.alpha > 0 && $0.bounds.width >= 100 && $0.bounds.height >= minSide
                && (WindowCatalog.isPanelLayer($0.layer) || ($0.layer == 0 && !isWorkApp($0.pid)))
        }
    }

    static func isDialog(_ node: UINode, _ window: any ComputerElement) -> Bool {
        subroles.contains(node.subrole) || window.text("AXModal") == "1" || !window.elements("AXSheets").isEmpty
    }

    private static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 3 && abs(a.minY - b.minY) < 3 && abs(a.width - b.width) < 3 && abs(a.height - b.height) < 3
    }

    /// `System Events: dialog "Title", text "Message", buttons "OK", "Cancel"`, every part quoted as screen data.
    private static func describe(app: String, window: any ComputerElement, node: UINode, titleAndButtonsOnly: Bool) -> String {
        var texts: [String] = [], buttons: [String] = []
        var stack = [(element: window, depth: 0)], visited = 0
        while let (element, depth) = stack.popLast(), visited < nodeLimit {
            visited += 1
            let child = element.node()
            guard !child.isSecure, !ComputerSafety.isPasswordLike(child) else { continue }
            let label = FrontSnapshot.clip(child.label, 120)
            if child.role == kAXButtonRole, let label, buttons.count < partLimit { buttons.append(label) }
            else if !titleAndButtonsOnly, child.role == kAXStaticTextRole, let label, texts.count < partLimit { texts.append(label) }
            if depth < depthLimit { stack.append(contentsOf: element.children().reversed().map { ($0, depth + 1) }) }
        }
        let quoted = { (text: String) in JSONValue.string(text).json }
        var parts = [FrontSnapshot.clip(node.title, 120).map { "dialog " + quoted($0) } ?? "dialog"]
        parts += texts.map { "text " + quoted($0) }
        if !buttons.isEmpty { parts.append("buttons " + buttons.map(quoted).joined(separator: ", ")) }
        return "\(app.isEmpty ? "An app" : app): " + parts.joined(separator: ", ")
    }
}
