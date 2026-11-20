import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RChat

private enum ReadLimits {
    static let listSeconds = 3.0
    /// Past `timeout_ms` one call may still be waiting on its own messaging timeout; the walk is abandoned only after both.
    static let walkGraceSeconds = 5.0
    static let timeoutRange = 100...120_000
    /// The most nodes one read walks, whatever it asked for. A query filters rows after the walk, so it searches this far even when the caller asked for fewer.
    static let queryMaxElements = 2000
}

enum TreeFormat: Sendable {
    case markdown, elements, both

    init?(_ name: String?, fullOutput: Bool) {
        switch name {
        case nil: self = fullOutput ? .both : .markdown
        case "markdown": self = .markdown
        case "elements": self = .elements
        case "both": self = .both
        default: return nil
        }
    }

    var name: String { switch self { case .markdown: "markdown"; case .elements: "elements"; case .both: "both" } }
}

/// The arguments of one `get_window_state`, read once.
struct WindowStateRequest: Sendable {
    let pid: pid_t
    let windowID: Int
    let session: String
    let query: String?
    let format: TreeFormat
    let since: String?
    let wantTree: Bool
    let wantScreenshot: Bool
    let verbose: Bool
    let fullOutput: Bool
    var options: TreeOptions
    let maxDepthArgument: Int?
    let maxEdge: Int?

    init(_ args: ComputerArguments) throws {
        guard let pid = args.pid, pid > 0, let window = args.int("window_id"), window >= 0 else {
            throw ComputerRefusal("invalid_arguments", "get_window_state needs pid and window_id (0 reads the app itself, its menu bar, for an app with no window); call list_windows for them.", next: "list_windows")
        }
        let full = args.bool("full_output") == true
        guard let format = TreeFormat(args.string("tree_format"), fullOutput: full) else {
            throw ComputerRefusal("invalid_arguments", "tree_format must be one of \"markdown\", \"elements\", \"both\".")
        }
        let query = args.string("query").flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        // Models sometimes spell "no baseline" as the string "null".
        let asked = args.string("since")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let since = full || ["", "null", "none"].contains(asked?.lowercased() ?? "") ? nil : asked
        let depth = args.int("max_depth").map { max($0, 1) }
        var options = TreeOptions()
        options.query = query
        options.maxDepth = depth ?? TreeOptions.defaultMaxDepth
        options.timeoutMillis = min(max(args.int("timeout_ms") ?? TreeOptions.defaultTimeoutMillis, ReadLimits.timeoutRange.lowerBound), ReadLimits.timeoutRange.upperBound)
        // The platform default, 2000, is for a full read; a model-facing read starts narrow and widens with max_elements.
        if let asked = args.int("max_elements") {
            options.maxElements = query == nil ? min(max(asked, 1), ReadLimits.queryMaxElements) : ReadLimits.queryMaxElements
        } else {
            options.maxElements = query != nil || full ? ReadLimits.queryMaxElements : TreeOptions.defaultMaxElements
        }
        options.collapseMenus = query == nil && !full

        self.pid = pid; windowID = window; session = args.session; self.format = format; self.query = query
        self.since = since
        wantTree = args.bool("include_accessibility_tree") != false
        wantScreenshot = args.bool("include_screenshot") != false
        verbose = args.bool("verbose") == true
        fullOutput = full
        self.options = options
        maxDepthArgument = depth
        maxEdge = args.int("max_image_dimension") ?? args.int("max_dimension").map { max($0, 1) }
    }

    var viewKey: ViewKey { ViewKey(query: query, maxElements: options.maxElements, maxDepth: maxDepthArgument) }
}

enum ScreenshotResult: Sendable {
    case skipped
    case shot(WindowShot)
    case failed(String)
}

extension RickComputerDriver {
    // MARK: list_windows

    func listWindows(_ args: ComputerArguments) async throws -> JSONValue {
        let own = ProcessInfo.processInfo.processIdentifier
        var windows = host.windows().filter { $0.pid != own && (args.bool("on_screen_only") != true || $0.isOnScreen) }
        // One pid lists every layer; unfiltered, only layer 0, since menus and overlays are not targets.
        if let pid = args.pid { windows = windows.filter { $0.pid == pid } } else { windows = windows.filter { $0.layer == 0 } }
        if let app = args.string("app") {
            var bundles: [pid_t: String] = [:]
            windows = windows.filter { window in
                if bundles[window.pid] == nil { bundles[window.pid] = NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier ?? "" }
                return WindowCatalog.matches(app, appName: window.appName, bundleID: bundles[window.pid])
            }
        }
        let ax = self.ax, candidates = windows, describing = args.pid != nil
        windows = try await bounded(ReadLimits.listSeconds) { WindowCatalog.reachable(candidates, ax: ax, describing: describing) } ?? candidates
        windows = WindowCatalog.withSpaces(windows)
        return ComputerReply.success(WindowCatalog.summary(windows), ["windows": .array(windows.map(\.json)), "current_space_id": windows.first?.currentSpaceID.map { .int($0) } ?? .null])
    }

    // MARK: get_window_state

    func windowState(_ args: ComputerArguments) async throws -> JSONValue {
        let request = try WindowStateRequest(args)
        guard request.wantTree || request.wantScreenshot else {
            return ComputerReply.failure("Nothing to return: both include_accessibility_tree:false and include_screenshot:false. Set at least one to true.")
        }
        let records = host.windows()
        // Window 0 is the app itself: its menu bar belongs to the app, so a read of it needs no window and has no screenshot.
        let appLevel = request.windowID == 0
        if !appLevel, let refusal = Self.scopeRefusal(WindowCatalog.owner(of: request.windowID, pid: request.pid, in: records), pid: request.pid, windowID: request.windowID) { throw refusal }

        // The screenshot and the tree use independent system services, so they overlap.
        let capture = host.capture, windowID = request.windowID, maxEdge = request.maxEdge, wanted = request.wantScreenshot && !appLevel
        async let screenshot = Self.screenshot(capture, windowID: windowID, maxEdge: maxEdge, wanted: wanted)
        var walk: TreeWalk?
        if request.wantTree {
            guard ax.isTrusted else { throw ComputerRefusal("permission_required", ComputerPermissions.accessibilityMessage, next: "check_permissions") }
            let app = ax.application(pid: request.pid), options = request.options, window = request.windowID, pid = request.pid
            let seconds = Double(options.timeoutMillis) * 2 / 1000 + ReadLimits.walkGraceSeconds
            guard let done = try await bounded(seconds, { TreeWalker.walk(application: app, window: appLevel ? nil : window, options: options, owner: { WindowCatalog.owner(of: window, pid: pid, in: records) }) }) else {
                return ComputerReply.failure("AX tree walk for pid=\(request.pid) did not return within \(Int(seconds)) s: an accessibility call stopped answering past the \(options.timeoutMillis) ms timeout_ms budget. Retry, or act by pixel (x,y) off a screenshot-only get_window_state (include_accessibility_tree:false).")
            }
            // The window can close, or move to another process, between the check above and the walk.
            if let scope = done.scope, let refusal = Self.scopeRefusal(scope, pid: request.pid, windowID: request.windowID) { throw refusal }
            walk = done
        }
        var shot = await screenshot
        // The bounds a pixel call maps onto must be from after the capture: a window that moved or resized while it was taken would skew every click.
        var settled = wanted ? host.windows() : records
        func current() -> WindowRecord? { settled.first { $0.windowID == request.windowID } ?? records.first { $0.windowID == request.windowID } }
        if case .shot(let taken) = shot, let bounds = current()?.bounds, !taken.matches(bounds) {
            // The capture was sized from a frame the window no longer has, so its pixels do not map linearly onto the window. Once more, now that the window has settled.
            shot = await Self.screenshot(capture, windowID: windowID, maxEdge: maxEdge, wanted: true)
            settled = host.windows()
            if case .shot(let again) = shot, let bounds = current()?.bounds, !again.matches(bounds) {
                shot = .failed("The window was being resized while it was captured, so the screenshot does not fit its frame and nothing could be aimed from it. Look again once it has stopped changing size.")
            }
        }
        return try await composeWindowState(request, walk: walk, shot: shot, window: current())
    }

    private static func screenshot(_ capture: @Sendable (Int, Int?) async throws -> WindowShot, windowID: Int, maxEdge: Int?, wanted: Bool) async -> ScreenshotResult {
        guard wanted else { return .skipped }
        do { return .shot(try await capture(windowID, maxEdge)) }
        catch is CancellationError { return .skipped }
        catch { return .failed(error.localizedDescription) }
    }

    /// A requested window that is not this pid's has no tree to give: the elements under the pid belong to other surfaces.
    static func scopeRefusal(_ owner: WindowOwner, pid: pid_t, windowID: Int) -> ComputerRefusal? {
        switch owner {
        case .samePid: nil
        case .unknown: scopeRefusal(.notFound, pid: pid, windowID: windowID)
        case .foreign(let other, let name): scopeRefusal(.ownerPidMismatch(pid: other, appName: name), pid: pid, windowID: windowID)
        }
    }

    static func scopeRefusal(_ scope: WindowScope, pid: pid_t, windowID: Int) -> ComputerRefusal? {
        switch scope {
        case .matched, .axUnresolved: nil
        case .notFound:
            ComputerRefusal("window_id_not_found", "window_id \(windowID) is not a live window (closed, or the id is stale). Call list_windows for current window_ids.",
                            next: "list_windows", ["pid": .int(Int(pid)), "window_id": .int(windowID)])
        case .ownerPidMismatch(let owner, let name):
            ComputerRefusal("window_owner_pid_mismatch", "window_id \(windowID) is owned by pid \(owner) (\"\(name)\"), not pid \(pid). macOS hosts a sandboxed app's Open/Save panel out-of-process. Read it with get_window_state on the app that owns it (\"\(name)\"), passing the same window.",
                            next: "list_windows", ["pid": .int(Int(pid)), "window_id": .int(windowID), "owner_pid": .int(Int(owner)), "owner_app_name": .string(name)])
        }
    }

    private func composeWindowState(_ request: WindowStateRequest, walk: TreeWalk?, shot: ScreenshotResult, window: WindowRecord?) async throws -> JSONValue {
        var snapshotID: UInt32?
        var retired: [UInt32] = []
        if let walk, walk.scope?.isMatched ?? true {
            let rows = walk.addressable
            let snapshot = ElementSnapshot(id: ElementToken.mint(), pid: request.pid, windowID: request.windowID, elements: rows.map(\.element), frames: rows.map(\.frame))
            retired = store.publish(snapshot, session: request.session)
            snapshotID = snapshot.id
        } else if walk == nil {
            // A screenshot-only read keeps the rows, and so the tokens, of the window's current snapshot.
            snapshotID = store.current(pid: request.pid, session: request.session).first { $0.windowID == request.windowID }?.id
        }
        let label = snapshotID.map(ElementToken.label)

        var data: [String: JSONValue] = ["window_id": .int(request.windowID), "pid": .int(Int(request.pid))]
        var images: [Data] = []
        var notices: [String] = []
        var pixelFrame: ScreenshotFrame?
        var size: CGSize?
        switch shot {
        case .skipped: break
        case .failed(let reason):
            data["screenshot_frame_valid"] = .bool(false)
            data["screenshot_error"] = .object(["code": .string("px_capture_unavailable"), "message": .string(reason)])
        case .shot(let image):
            let bounds = window?.bounds ?? .zero
            let capture = ComputerCapture(id: "c" + String(format: "%08x", ElementToken.mint()), pid: request.pid, windowID: request.windowID, bounds: bounds, pixelSize: image.pixelSize)
            store.record(capture, session: request.session)
            if let local = image.image { LocalShots.put(capture.id, local) }
            images = [image.png]
            size = image.pixelSize
            data["capture_id"] = .string(capture.id)
            data["screenshot_width"] = .int(Int(image.pixelSize.width))
            data["screenshot_height"] = .int(Int(image.pixelSize.height))
            data["screenshot_mime_type"] = .string("image/png")
            data["screenshot_frame_valid"] = .bool(true)
            if bounds.width > 0 {
                let scale = Double(image.pixelSize.width / bounds.width)
                data["screenshot_scale"] = .number(scale)
                data["window_bounds"] = .rect(bounds)
                pixelFrame = ScreenshotFrame(origin: bounds.origin, scale: scale)
            }
        }
        if let window {
            if !window.appName.isEmpty { data["app_name"] = .string(window.appName) }
            if !window.title.isEmpty { data["window_title"] = .string(window.title) }
        }
        if let label { data["snapshot_id"] = .string(label) }
        if !retired.isEmpty {
            let ids = retired.map(ElementToken.label)
            data["invalidated_snapshot_ids"] = .array(ids.map { .string($0) })
            notices.append("Invalidated snapshots \(ids.joined(separator: ", ")): their element_tokens are stale.")
        }

        var header = "window_id=\(request.windowID) pid=\(request.pid)"
        if let size { header += " size=\(Int(size.width))x\(Int(size.height))" }
        var body = ""
        if let walk {
            let rows = MarkdownRow.parse(walk.markdown)
            let outcome: SinceOutcome
            if let snapshotID { outcome = sinceOutcome(request, rows: rows, markdown: walk.markdown, current: snapshotID) }
            else if let since = request.since { outcome = .fallback(reason: "no_snapshot", since: since) }
            else { outcome = .absent }
            if let snapshotID {
                store.remember(ReadMemory(id: snapshotID, pid: request.pid, windowID: request.windowID, key: request.viewKey, rows: rows, at: .now), session: request.session)
            }
            let count = walk.addressable.count
            header += " elements=\(count)"
            if let label { header += " snapshot_id=\(label)" }
            data["element_count"] = .int(count)
            data["total_element_count"] = .int(count)
            data["elements_complete"] = .bool(false)
            data["truncated"] = .bool(walk.stop != nil)
            data["tree_format"] = .string(request.format.name)
            if let stop = walk.stop { data["truncation_reason"] = .string(stop.rawValue) }
            if let note = walk.note { data["truncation_hint"] = .string(note) }
            if request.verbose {
                data["nodes_visited"] = .int(walk.visited); data["nodes_pending"] = .int(walk.pending)
                data["walk_elapsed_ms"] = .int(walk.elapsedMillis); data["timeout_ms"] = .int(walk.timeoutMillis)
            }
            if let degraded = Self.degradation(walk) { data.merge(degraded) { _, new in new } }

            var listed = walk.addressable
            if request.query != nil {
                let visible = TreeWalker.indices(in: walk.markdown)
                listed = listed.filter { visible.contains($0.index ?? -1) }
            }
            let shown = walk.note.map { walk.markdown + "\n" + $0 } ?? walk.markdown
            switch outcome {
            case .diff(let report, let since):
                let focus = report.isEmpty ? await focusedElementDescription(request.pid, walk) : nil
                body = report.render(since: since, snapshot: label, focus: focus)
                data["since"] = .string(since)
                data["since_status"] = .string(report.isEmpty ? "no_change" : "diff")
                data["tree_diff"] = .string(body)
                data["diff_counts"] = .object(["added": .int(report.added.count), "changed": .int(report.changed.count), "removed": .int(report.removed.count)])
                if let focus { data["focused_element"] = .string(focus) }
                let changed = Set((report.added + report.changed).compactMap(\.index))
                listed = listed.filter { changed.contains($0.index ?? -1) }
                let sheet = listed.filter(\.inSheet).compactMap(\.index)
                if !sheet.isEmpty { data["sheet_rows"] = .array(sheet.map { .int($0) }) }
                if walk.stop != nil, let last = rows.compactMap(\.index).max(), let label {
                    header += "\nthis read stops at row [\(last)]: rows past it from a larger read are not in \(label)"
                }
            case .fallback, .absent:
                if case .fallback(let reason, let since) = outcome {
                    data["since"] = .string(since)
                    data["since_status"] = .string(reason)
                    header += "\nsince=\(since): \(Self.fallbackText(reason)); full read follows."
                }
                if request.format == .elements {
                    body = "(tree is in structuredContent.elements; pass tree_format \"markdown\" for the compact text rendering)" + (walk.note.map { "\n" + $0 } ?? "")
                } else {
                    body = shown
                    data["tree_markdown"] = .string(shown)
                }
                if request.format == .markdown, let label { header += Self.tokenHint(label, rows: rows, truncated: walk.stop != nil) }
            }
            if request.format != .markdown {
                data["elements"] = .array(listed.map { Self.entry($0, snapshot: snapshotID, pixelFrame: pixelFrame) })
            }
        } else if let label {
            header += " snapshot_id=\(label)"
        }
        let text = header + (body.isEmpty ? "" : "\n\n" + body) + notices.map { "\n" + $0 }.joined()
        return ComputerReply.success(text, data, images: images)
    }
}
