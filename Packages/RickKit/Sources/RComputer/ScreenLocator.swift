import AppKit
import ApplicationServices
import os
import RChat
import ScreenCaptureKit

/// Where a label is on screen, in global Quartz points.
public struct ScreenMatch: Sendable, Equatable {
    public let frame: CGRect
    /// What was matched, with its role and app, and how many equally good matches there were.
    public let note: String
}

/// A control found again by app, role and title: where it is now, in global Quartz points, and its live state.
public struct ElementSighting: Sendable, Equatable {
    public let frame: CGRect
    public let value: String
    public let focused: Bool
    /// The live element, so ink can follow it when it moves. Nil for a sighting that has none.
    var element: (any UIElementRef)? = nil

    public static func == (a: Self, b: Self) -> Bool { a.frame == b.frame && a.value == b.value && a.focused == b.focused }
}

/// Resolves "the thing labeled X" to a frame: the accessibility trees of the apps showing windows first, then the pixels.
public enum ScreenLocator {
    static let accessibilitySeconds = 0.8
    static let walkNodes = 2500
    static let matchLimit = 64
    /// Longest side of the display image Vision reads, in pixels.
    static let ocrEdge = 3840

    private struct Hit: Sendable {
        let frame: CGRect
        let text: String
        let kind: String
        let app: String
        let pid: pid_t
        let quality: Int
        /// Outside every window of its app, such as a desktop icon.
        let ambient: Bool
        let value: String
        let focused: Bool
        let element: any UIElementRef
        var rank = 0
    }

    /// The best visible match. Exact beats prefix beats contains; then the frontmost window; then the nearest to the mouse.
    /// A miss throws, naming the matches that are covered or off screen so the model can choose without another read.
    /// O(apps with windows x nodes read) for the walks, which run in parallel and are time-bounded, then O(matches^2) to merge nested duplicates.
    /// The pixel fallback is one capture and one Vision pass per display.
    public static func find(_ label: String) async throws -> ScreenMatch {
        let needle = label.folded
        guard !needle.isEmpty else { throw ChatError.invalidRequest("text: needs the visible label, such as text:Safari.") }
        let permissions = ComputerPermissions.current
        guard permissions.accessibility || permissions.screenRecording else { throw SoftFailure(ComputerPermissions.accessibilityMessage) }
        let cursor = CGEvent(source: nil)?.location ?? .zero
        var hidden: [String] = []
        if permissions.accessibility {
            let (match, others) = await accessibilityMatch(needle, cursor: cursor)
            if let match { return match }
            hidden = others
        }
        if permissions.screenRecording, let match = await ocrMatch(needle, cursor: cursor) { return match }
        let covered = hidden.isEmpty ? "" : " Matches that are not drawn on: \(hidden.joined(separator: "; "))."
        throw ChatError.invalidRequest("No visible element or text matching '\(label.brief(40))' on any display.\(covered) Use the label as it is written on screen, a token from computer get_window_state, or at: cursor or screen.")
    }

    /// The control of `app` with this role (any when empty) and title, read fresh, so a moved, resized or re-scaled window never leaves a stale frame. The best title match, then the frontmost window.
    /// Nil when it does not show. O(nodes read), time-bounded, one walk per window-owning process of the app.
    public static func locate(app: String, role: String, title: String) async -> ElementSighting? {
        let needle = title.folded, appName = app.folded
        guard !needle.isEmpty, ComputerPermissions.current.accessibility else { return nil }
        let own = ProcessInfo.processInfo.processIdentifier
        let windows = WindowCatalog.all(onScreenOnly: true, desktopElements: true).filter { $0.pid != own && $0.bounds.width > 0 && $0.bounds.height > 0 }
        var owners: [pid_t: String] = [:]
        for window in windows where window.appName.folded == appName && !SensitiveApps.covers(bundleID: NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier ?? "", name: window.appName) { owners[window.pid] = window.appName }
        let wanted = roleKey(role)
        let displays = ActiveDisplays.bounds()
        let hits = await withTaskGroup(of: [Hit].self) { group in
            for (pid, name) in owners { group.addTask { (try? await bounded(accessibilitySeconds + 0.2) { walk(pid, name: name, needle: needle) }) ?? [] } }
            return await group.reduce(into: []) { $0 += $1 }
        }
        let shown = hits.filter { wanted.isEmpty || $0.kind.folded.replacingOccurrences(of: " ", with: "") == wanted }.compactMap { hit -> Hit? in
            guard let rank = standing(of: hit, in: windows, on: displays).rank else { return nil }
            var ranked = hit
            ranked.rank = rank
            return ranked
        }
        guard let best = shown.max(by: { ($0.quality, $0.rank) < ($1.quality, $1.rank) }) else { return nil }
        return ElementSighting(frame: best.frame, value: best.value, focused: best.focused, element: best.element)
    }

    /// Whether `app` has a control with this role (any when empty) and title in its windows or menus, drawn or not: the items of a closed menu count. False when the app is not running. True when it cannot be told, for want of
    /// accessibility access, in a sensitive app, or from a tree too big to read whole, so a control is never called made up on a guess. O(nodes read), time-bounded, one walk per process of the app.
    public static func exists(app: String, role: String, title: String) async -> Bool {
        let needle = title.folded, name = app.folded, wanted = roleKey(role)
        guard !needle.isEmpty, ComputerPermissions.current.accessibility else { return true }
        let running = NSWorkspace.shared.runningApplications.filter { $0.localizedName?.folded == name && !$0.isTerminated }
        if running.contains(where: { SensitiveApps.covers(bundleID: $0.bundleIdentifier ?? "", name: $0.localizedName ?? app) }) { return true }
        let answers = await withTaskGroup(of: Bool.self) { group in
            for pid in running.map(\.processIdentifier) { group.addTask { (try? await bounded(accessibilitySeconds + 0.2) { holds(pid, role: wanted, needle: needle) }) ?? true } }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        return answers.contains(true)
    }

    /// Runs off the main thread. True when a node matches, or when the walk ran out of budget before it could say.
    private static func holds(_ pid: pid_t, role wanted: String, needle: String) -> Bool {
        var budget = WalkBudget(seconds: accessibilitySeconds, maxNodes: walkNodes)
        var found = false
        ElementSearch.walk(SystemComputerBackend().root(pid: pid), budget: &budget) { _, _, node in
            guard !found, !node.isSecure, best([node.title, node.desc, node.value], for: needle) != nil else { return }
            found = wanted.isEmpty || words(node.role).folded.replacingOccurrences(of: " ", with: "") == wanted
        }
        return found || budget.exhausted
    }

    private static func roleKey(_ role: String) -> String { role.folded.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "ax", with: "", options: .anchored) }

    /// What shows at a screen point: the accessibility label there when an app answers, and the front window's app and title.
    /// O(windows) and one accessibility call, time-bounded. Nil when the point is over nothing known.
    public static func under(_ point: CGPoint) async -> String? {
        let own = ProcessInfo.processInfo.processIdentifier
        guard let window = WindowCatalog.all(onScreenOnly: true, desktopElements: true).first(where: { $0.pid != own && $0.bounds.width > 0 && $0.bounds.contains(point) }) else { return nil }
        let owner = NSRunningApplication(processIdentifier: window.pid)
        if SensitiveApps.covers(bundleID: owner?.bundleIdentifier ?? "", name: window.appName) || SensitiveApps.hidesWindow(bundleID: owner?.bundleIdentifier ?? "", title: window.title.isEmpty ? nil : window.title) { return nil }
        let node = ComputerPermissions.current.accessibility ? (try? await bounded(0.5) { elementNode(at: point, pid: window.pid) }) ?? nil : nil
        if let node, !node.isSecure, !ComputerSafety.isPasswordLike(node), let label = [node.title, node.desc, node.value].first(where: { !$0.isEmpty }) {
            return "\"\(label.brief(40))\" (\(words(node.role)), \(window.appName))"
        }
        return window.title.isEmpty ? window.appName : "\(window.appName) window \"\(window.title.brief(40))\""
    }

    /// Asked of the app that owns the window under the point, so a hung or unrelated app cannot answer for it.
    private static func elementNode(at point: CGPoint, pid: pid_t) -> UINode? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var element: AXUIElement?
        return AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success ? element.map { AXElement(element: $0).node() } : nil
    }

    // MARK: Accessibility

    /// The best visible match, else the matches that are covered or off screen, described for the model.
    private static func accessibilityMatch(_ needle: String, cursor: CGPoint) async -> (match: ScreenMatch?, hidden: [String]) {
        let own = ProcessInfo.processInfo.processIdentifier
        let windows = WindowCatalog.all(onScreenOnly: true, desktopElements: true).filter { $0.pid != own && $0.bounds.width > 0 && $0.bounds.height > 0 }
        var seen = Set<pid_t>()
        var apps = windows.compactMap { window -> (pid: pid_t, name: String)? in
            guard seen.insert(window.pid).inserted, let app = NSRunningApplication(processIdentifier: window.pid),
                  !SensitiveApps.covers(bundleID: app.bundleIdentifier ?? "", name: app.localizedName ?? window.appName) else { return nil }
            return (window.pid, app.localizedName ?? window.appName)
        }
        if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: KnownApps.finder).first, seen.insert(finder.processIdentifier).inserted {
            apps.append((finder.processIdentifier, finder.localizedName ?? "Finder"))
        }
        let displays = ActiveDisplays.bounds()
        let hits = await withTaskGroup(of: [Hit].self) { group in
            for app in apps { group.addTask { (try? await bounded(accessibilitySeconds + 0.2) { walk(app.pid, name: app.name, needle: needle) }) ?? [] } }
            return await group.reduce(into: []) { $0 += $1 }
        }
        var visible: [Hit] = []
        var hidden: [(hit: Hit, why: String)] = []
        for hit in hits {
            let (rank, why) = standing(of: hit, in: windows, on: displays)
            if let rank {
                var ranked = hit
                ranked.rank = rank
                visible.append(ranked)
            } else {
                hidden.append((hit, why))
            }
        }
        let order = visible.sorted { a, b in
            if a.quality != b.quality { return a.quality > b.quality }
            if a.rank != b.rank { return a.rank > b.rank }
            return distance(a.frame, cursor) < distance(b.frame, cursor)
        }
        let better = hidden.filter { $0.hit.quality > (order.first?.quality ?? 0) }.sorted { $0.hit.quality > $1.hit.quality }
        var seenLabels = Set<String>()
        let unseen = better.filter { seenLabels.insert("\($0.hit.app)|\($0.hit.text)").inserted }.prefix(4).map { "\(describe($0.hit)) at \(position($0.hit.frame)), \($0.why)" }
        guard let best = order.first else { return (nil, unseen) }
        var distinct: [Hit] = []
        for hit in order.prefix(while: { $0.quality == best.quality }) where !distinct.contains(where: { $0.pid == hit.pid && $0.frame.intersects(hit.frame) }) { distinct.append(hit) }
        let note = describe(best, matches: distinct.count) + (unseen.isEmpty ? "" : "; better matches not drawn on: " + unseen.joined(separator: "; "))
        return (ScreenMatch(frame: best.frame, note: note), unseen)
    }

    /// The stacking rank of what shows `hit`, or why nothing does. An ambient element lies beneath every ordinary window. O(windows).
    private static func standing(of hit: Hit, in windows: [WindowRecord], on displays: [CGRect]) -> (rank: Int?, why: String) {
        let center = CGPoint(x: hit.frame.midX, y: hit.frame.midY)
        guard displays.contains(where: { $0.contains(center) }) else { return (nil, "off every display") }
        let base = windows.first { $0.pid == hit.pid && $0.bounds.contains(center) && !(hit.ambient && $0.layer == 0) }
        guard base != nil || hit.ambient else { return (nil, "in a window that is not on screen") }
        let covers: (WindowRecord) -> Bool = { window in
            guard let base else { return window.layer >= 0 }
            return window.pid != hit.pid && window.zIndex > base.zIndex && (window.layer == base.layer || (window.layer == 0 && base.layer < 0))
        }
        if let above = windows.first(where: { $0.bounds.contains(center) && covers($0) }) { return (nil, "covered by \(above.appName)") }
        return (base?.zIndex ?? 0, "")
    }

    /// Runs off the main thread: every accessibility call is IPC to the other app.
    private static func walk(_ pid: pid_t, name: String, needle: String) -> [Hit] {
        var budget = WalkBudget(seconds: accessibilitySeconds, maxNodes: walkNodes)
        var hits: [Hit] = []
        var container = ""
        ElementSearch.walk(SystemComputerBackend().root(pid: pid), budget: &budget) { element, path, node in
            if path.count == 1 { container = node.role }
            guard hits.count < matchLimit, let frame = node.frame, frame.width > 0, frame.height > 0, !node.isSecure,
                  let (quality, text) = best([node.title, node.desc, node.value], for: needle), !ComputerSafety.isPasswordLike(node) else { return }
            hits.append(Hit(frame: frame, text: text, kind: words(node.role), app: name, pid: pid, quality: quality, ambient: ![kAXWindowRole, kAXMenuBarRole].contains(container), value: node.value, focused: node.focused, element: element))
        }
        return hits
    }

    // MARK: Pixels

    /// One capture and one Vision pass per display, the display holding the mouse first so ties go to it. O(displays x pass). Each display's read is held to the time its tiles need
    /// (`RickLimits.Timeouts.ocrBudget(tiles:)`) and keeps the lines of the tiles it finished, so a slow display costs the others nothing.
    private static func ocrMatch(_ needle: String, cursor: CGPoint) async -> ScreenMatch? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let content = try? await ScreenshotTimeout.content(excludingDesktopWindows: false, onScreenWindowsOnly: true) else { return nil }
        let hidden = SensitiveApps.hiddenApps(in: content, ownPID: ownPID)
        let underCursor = { (display: SCDisplay) in CGDisplayBounds(display.displayID).contains(cursor) }
        var found: [(quality: Int, frame: CGRect, text: String)] = []
        for display in content.displays.filter(underCursor) + content.displays.filter({ !underCursor($0) }) {
            let bounds = CGDisplayBounds(display.displayID)
            let filter = SCContentFilter(display: display, excludingApplications: hidden, exceptingWindows: [])
            let scale = CGFloat(filter.pointPixelScale)
            let size = WindowCapture.fit(CGSize(width: bounds.width * scale, height: bounds.height * scale), maxEdge: ocrEdge)
            let budget = DesktopOCR.budget(of: size)
            guard let image = try? await ScreenshotTimeout.captureImage(filter, .still(width: Int(size.width), height: Int(size.height)), limit: budget), !Task.isCancelled else { continue }
            let lines = await DesktopOCR.recognize(image, size: bounds.size, limit: 500, substring: needle, within: budget)
            found += lines.compactMap { line in best([line.text], for: needle).map { ($0.0, line.rect.offsetBy(dx: bounds.minX, dy: bounds.minY), $0.1) } }
        }
        let order = found.sorted { a, b in a.quality != b.quality ? a.quality > b.quality : distance(a.frame, cursor) < distance(b.frame, cursor) }
        guard let first = order.first else { return nil }
        return ScreenMatch(frame: first.frame, note: describe(first.text, kind: "screen text", app: "", quality: first.quality, matches: order.prefix { $0.quality == first.quality }.count))
    }

    // MARK: Matching

    /// 3 exact, 2 prefix, 1 contains, over the strongest field; `needle` is already folded.
    static func best(_ fields: [String], for needle: String) -> (Int, String)? {
        var found: (Int, String)?
        for field in fields where !field.isEmpty {
            let folded = field.folded
            let quality = folded == needle ? 3 : folded.hasPrefix(needle) ? 2 : folded.contains(needle) ? 1 : 0
            if quality > (found?.0 ?? 0) { found = (quality, field) }
        }
        return found
    }

    private static func describe(_ text: String, kind: String, app: String, quality: Int, matches: Int) -> String {
        let facts = [kind, app, quality < 3 ? "partial match" : "", matches > 1 ? "1 of \(matches) matches" : ""].filter { !$0.isEmpty }.joined(separator: ", ")
        return "\"\(text.brief(40))\" (\(facts))"
    }

    private static func describe(_ hit: Hit, matches: Int = 1) -> String { describe(hit.text, kind: hit.kind, app: hit.app, quality: hit.quality, matches: matches) }

    private static func position(_ frame: CGRect) -> String { String(format: "x=%.0f y=%.0f", frame.minX, frame.minY) }

    /// `AXStaticText` as "static text".
    private static func words(_ role: String) -> String {
        (role.hasPrefix("AX") ? String(role.dropFirst(2)) : role).reduce(into: "") { $0 += $1.isUppercase && !$0.isEmpty ? " " + $1.lowercased() : $1.lowercased() }
    }

    private static func distance(_ frame: CGRect, _ point: CGPoint) -> CGFloat { hypot(frame.midX - point.x, frame.midY - point.y) }
}
