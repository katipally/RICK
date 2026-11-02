import AppKit
import ApplicationServices
import ImageIO

/// Window-local screenshots and background-only input. Refusals never escalate to foreground HID.
@MainActor
final class CUADesktopDriver: DesktopDriving {
    private let client: any CUACalling
    private let overlay: DesktopOverlay?
    private let skylight: SkyLightGate.Status
    private let frontmost: @MainActor () -> pid_t?
    private let ownBrowser: (any OwnBrowserInput)?
    private let sessionID = UUID().uuidString
    private var finished = false
    private var captured: (window: DesktopWindow, image: CGImage, id: String)?

    init(client: any CUACalling, overlay: DesktopOverlay? = nil, skylight: SkyLightGate.Status = SkyLightGate.current, ownBrowser: (any OwnBrowserInput)? = nil,
         frontmost: @escaping @MainActor () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }) {
        self.client = client; self.overlay = overlay; self.skylight = skylight; self.ownBrowser = ownBrowser; self.frontmost = frontmost
    }
    func finish() { finished = true; captured = nil; overlay?.hide(); Task { await client.close() } }
    func pauseForApproval() { overlay?.hide() }

    private func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        let result = try await client.call(tool, arguments)
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        try Self.requireSuccess(result)
        return result
    }
    /// A refusal means the driver sent nothing, so the next rung may try. Anything else that is not success is not retried.
    static func refusalReason(_ result: JSONValue) -> String? {
        let data = result["structuredContent"]
        let code = data?["code"]?.string ?? data?["error"]?["code"]?.string
        guard data?["effect"] == .string("refused") || data?["status"] == .string("refused")
                || ["background_unavailable", "background_occluded", "invalid_argument"].contains(code) else { return nil }
        let text = result["content"]?.array?.compactMap { $0["text"]?.string }.joined(separator: " ") ?? ""
        return String(((code.map { "\($0): " } ?? "") + (text.isEmpty ? "the driver refused the operation" : text)).prefix(300))
    }

    private func attempt(_ tool: String, _ arguments: [String: JSONValue]) async throws -> RungOutcome {
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        if tool == PageInput.tool { return try await deliverToOwnBrowser(arguments) }
        let result = try await client.call(tool, arguments)
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        if let reason = Self.refusalReason(result) { return .skipped(reason) }
        try Self.requireSuccess(result)
        return .delivered
    }

    private func deliverToOwnBrowser(_ arguments: [String: JSONValue]) async throws -> RungOutcome {
        guard let ownBrowser, let input = PageInput(wire: arguments) else { return .skipped("Rick has no browser of its own to send this to.") }
        let outcome = try await ownBrowser.deliver(input)
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        switch outcome {
        case .delivered: return .delivered
        case .skipped(let reason): return .skipped(reason)
        }
    }

    static func requireSuccess(_ result: JSONValue) throws {
        let data = result["structuredContent"]
        guard result["isError"] != .bool(true), data?["effect"] != .string("refused"),
              data?["status"] != .string("refused"), data?["effect"] != .string("failed") else {
            let reason = result["content"]?.array?.compactMap { $0["text"]?.string }.joined(separator: " ") ?? "Computer driver refused the operation."
            throw SoftFailure(String(reason.prefix(600)))
        }
        guard data?["actual_delivery"] != .string("foreground"), data?["delivery"]?["actual"] != .string("foreground") else {
            throw SoftFailure("The driver reported foreground delivery. Background control stopped; inspect the current state.")
        }
    }

    func windows(bundleID: String) async throws -> [DesktopWindow] {
        var args: [String: JSONValue] = ["on_screen_only": .bool(true)]
        if !bundleID.isEmpty { args["app"] = .string(bundleID) }
        let response = try await call("list_windows", args)
        return (response["structuredContent"]?["windows"]?.array ?? []).compactMap { item in
            guard let id = item["window_id"]?.integer, let pid = item["pid"]?.integer,
                  pid > 0, pid <= Int(Int32.max), let app = NSRunningApplication(processIdentifier: Int32(pid)),
                  let bundle = app.bundleIdentifier, bundleID.isEmpty || bundle == bundleID,
                  pid != Int(ProcessInfo.processInfo.processIdentifier), let frame = Self.frame(item["bounds"]),
                  frame.width > 40, frame.height > 40 else { return nil }
            return DesktopWindow(id: id, bundleID: bundle, pid: Int32(pid), title: item["title"]?.string ?? "", frame: frame)
        }
    }
    func launch(bundleID: String) async throws {
        guard bundleID != Bundle.main.bundleIdentifier else { throw SoftFailure("Rick cannot target itself.") }
        _ = try await call("launch_app", ["bundle_id": .string(bundleID), "session": .string(sessionID)])
        captured = nil
    }

    func observe(_ window: DesktopWindow, fullDisplay: Bool, maxPixels: Int) async throws -> DesktopObservation {
        captured = nil
        guard !fullDisplay else { throw SoftFailure("Background control captures one window. Use observe amount=0; use computer menu for menu-bar actions.") }
        guard let current = try await windows(bundleID: window.bundleID).first(where: { $0.id == window.id && $0.pid == window.pid }) else {
            throw SoftFailure("The target window closed or left this Space. List windows again.")
        }
        let result = try await call("get_window_state", ["pid": .number(Double(window.pid)), "window_id": .number(Double(window.id)),
            "session": .string(sessionID), "tree_format": .string("elements"), "max_elements": .number(350),
            "include_screenshot": .bool(true), "max_image_dimension": .number(Double(max(1, Int(sqrt(Double(maxPixels))))))])
        let structured = result["structuredContent"]
        guard structured?["pid"] == .number(Double(window.pid)), structured?["window_id"] == .number(Double(window.id)),
              let captureID = structured?["capture_id"]?.string, !captureID.isEmpty,
              let block = result["content"]?.array?.first(where: { $0["type"] == .string("image") && $0["mimeType"] == .string("image/png") }),
              let encoded = block["data"]?.string, let data = Data(base64Encoded: encoded), data.count <= 6_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw SoftFailure("The driver returned no identity-bound PNG capture. No input can be sent; observe again.")
        }
        let elements = (structured?["elements"]?.array ?? []).compactMap { row -> DesktopElement? in
            guard let token = row["element_token"]?.string, let frame = Self.frame(row["frame"]) else { return nil }
            return DesktopElement(ref: token, role: row["role"]?.string ?? "AXGroup",
                label: row["title"]?.string ?? row["label"]?.string ?? row["description"]?.string ?? "", frame: frame)
        }
        captured = (current, image, captureID)
        overlay?.show(app: NSRunningApplication(processIdentifier: window.pid)?.localizedName ?? window.bundleID)
        return DesktopObservation(window: current, image: image, captureFrame: current.frame, elements: elements)
    }

    func perform(_ args: DesktopArguments, observation: DesktopObservation) async throws {
        try Task.checkCancellation()
        guard !finished, let capture = captured, capture.window == observation.window, capture.image === observation.image else {
            throw SoftFailure("The background capture is stale. Observe again before acting.")
        }
        try DesktopSession.validate(args, observation: observation)
        let siblings = try await windows(bundleID: observation.window.bundleID).filter { $0.pid == observation.window.pid }
        guard let window = siblings.first(where: { $0.id == observation.window.id }), window.frame == observation.window.frame else {
            throw SoftFailure("The target window moved, resized or changed owner. Observe again.")
        }
        var traits = AppTraits.of(pid: window.pid, windowCount: siblings.count)
        traits.isOwnBrowser = await Self.owns(ownBrowser, pid: window.pid, traits: traits)
        if args.operation != .wait, let reason = KnownFailures.refusal(args.operation, key: args.text, traits: traits) {
            throw SoftFailure("Refused \(args.operation.rawValue) in \(window.bundleID). \(reason)")
        }
        if args.operation == .typeText || args.operation == .key {
            let point: CGPoint? = args.operation == .typeText && (args.mark > 0 || args.x != 0 || args.y != 0)
                ? try DesktopCoordinates(frame: observation.captureFrame, width: observation.image.width, height: observation.image.height).point(x: args.x, y: args.y) : nil
            let probe = try await bounded(1.5) { () -> (safe: Bool, focusedWindow: CGRect?) in
                let backend = SystemComputerBackend()
                guard backend.permissions.accessibility else { return (false, nil) }
                if let point {
                    var nodes: [UINode] = []
                    var budget = WalkBudget(seconds: 1, maxNodes: 1500)
                    ElementSearch.walk(backend.root(pid: window.pid), budget: &budget) { _, _, node in
                        if node.frame?.contains(point) == true { nodes.append(node) }
                    }
                    return (Self.safeKeyboardTarget(focused: nil, underPoint: nodes), nil)
                }
                return (Self.safeKeyboardTarget(focused: backend.focused(pid: window.pid)?.node(), underPoint: nil),
                        backend.root(pid: window.pid).related(kAXFocusedWindowAttribute)?.node().frame)
            }
            guard let probe, probe.safe else { throw SoftFailure("Keyboard input refused: its exact field is secure or could not be checked through Accessibility. Ask the user to complete sign-in, then observe again.") }
            if point == nil, let reason = KeyFocusGuard.refusal(target: window.frame, focusedWindow: probe.focusedWindow, siblings: siblings.count) { throw SoftFailure(reason) }
        }
        captured = nil // A failed or cancelled dispatch must not reuse the previous capability.
        if args.operation == .wait { try await Task.sleep(for: .milliseconds(args.amount)); return }
        let plans = try Self.route(args, observation: observation, captureID: capture.id, sessionID: sessionID, traits: traits, skylight: skylight)
        let coordinates = DesktopCoordinates(frame: observation.captureFrame, width: observation.image.width, height: observation.image.height)
        overlay?.show(app: NSRunningApplication(processIdentifier: window.pid)?.localizedName ?? window.bundleID)
        if args.operation != .key, args.operation != .typeText || args.x != 0 || args.y != 0, let point = try? coordinates.point(x: args.x, y: args.y) { overlay?.move(to: point) }
        let before = frontmost()
        _ = try await ActionLadder.run(args.operation.rawValue, plans: plans) { try await attempt($0, $1) }
        if [.click, .doubleClick, .rightClick].contains(args.operation) { overlay?.pulse() }
        let after = frontmost()
        if FocusStealGuard.moved(before: before, after: after) {
            throw SoftFailure("Input was delivered, but the frontmost app changed (pid \(before.map(String.init) ?? "none") to \(after.map(String.init) ?? "none")). Background control paused; observe and check the current state before continuing.")
        }
    }

    /// The accessibility element a click at this point would press, if one covers it.
    static func pressable(at args: DesktopArguments, in observation: DesktopObservation) -> DesktopElement? {
        let pressables: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXLink", "AXDisclosureTriangle"]
        guard let point = try? DesktopCoordinates(frame: observation.captureFrame, width: observation.image.width, height: observation.image.height).point(x: args.x, y: args.y) else { return nil }
        return observation.elements.filter { pressables.contains($0.role) && $0.frame.contains(point) }.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// Every rung's plan for a request, without sending anything. Rungs that cannot apply say why.
    static func route(_ args: DesktopArguments, observation: DesktopObservation, captureID: String, sessionID: String,
                      traits: AppTraits, skylight: SkyLightGate.Status) throws -> [RungPlan] {
        let pixel = try request(args, observation: observation, captureID: captureID, sessionID: sessionID)
        var plans: [RungPlan] = []
        if args.operation == .click, let element = pressable(at: args, in: observation) {
            var arguments = pixel.arguments
            arguments["x"] = nil; arguments["y"] = nil
            arguments["element_token"] = .string(element.ref)
            plans.append(.send(.ax, "click", arguments))
        } else {
            plans.append(.skip(.ax, args.operation == .click ? "no pressable accessibility element at this point" : "\(args.operation.rawValue) has no accessibility action"))
        }
        plans.append(cdpPlan(args, observation: observation, traits: traits))
        let keystroke = args.operation == .key || args.operation == .typeText
        let blocked: String? = if case .broken(let why) = skylight { "SkyLight path disabled: \(why)" } else { nil }
        plans.append(keystroke ? .skip(.windowEvent, "keystrokes are not pointer events") : blocked.map { .skip(.windowEvent, $0) } ?? .send(.windowEvent, pixel.tool, pixel.arguments))
        plans.append(!keystroke ? .skip(.pidKey, "\(args.operation.rawValue) is not a keystroke") : blocked.map { .skip(.pidKey, $0) } ?? .send(.pidKey, pixel.tool, pixel.arguments))
        return plans
    }

    /// Whether the window belongs to the browser Rick launched. The user's own browser is a different process, so it never matches.
    static func owns(_ browser: (any OwnBrowserInput)?, pid: pid_t, traits: AppTraits) async -> Bool {
        guard traits.isChromium, let browser else { return false }
        return await browser.processID == pid
    }

    /// Page input for Rick's own browser, sent over CDP so it needs no focus. Any other Chromium app, the user's own browser included, is skipped.
    static func cdpPlan(_ args: DesktopArguments, observation: DesktopObservation, traits: AppTraits) -> RungPlan {
        guard traits.isOwnBrowser else {
            return .skip(.cdp, traits.isChromium ? "no DOM target is bound to this window; page content goes through the browser tool" : "not a Chromium app")
        }
        let frame = observation.captureFrame
        let coordinates = DesktopCoordinates(frame: frame, width: observation.image.width, height: observation.image.height)
        func local(_ x: Int, _ y: Int) -> (x: Double, y: Double)? {
            (try? coordinates.point(x: x, y: y)).map { (Double($0.x - frame.minX), Double($0.y - frame.minY)) }
        }
        let input: PageInput?
        switch args.operation {
        case .click, .doubleClick, .rightClick:
            input = local(args.x, args.y).map { .click(x: $0.x, y: $0.y, right: args.operation == .rightClick, count: args.operation == .doubleClick ? 2 : 1) }
        case .scroll:
            input = local(args.x, args.y).map { .scroll(x: $0.x, y: $0.y, deltaY: Double(args.amount)) }
        case .typeText:
            let aimed = args.mark > 0 || args.x != 0 || args.y != 0
            let point = aimed ? local(args.x, args.y) : nil
            input = aimed && point == nil ? nil : .type(args.text, x: point?.x, y: point?.y)
        case .key:
            let parts = args.text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            let modifiers = parts.dropLast().map { $0 == "command" ? "cmd" : $0 == "control" ? "ctrl" : $0 == "option" ? "alt" : $0 }
            if modifiers.contains("cmd") { return .skip(.cdp, "command shortcuts belong to the browser itself and are not sent to the page") }
            input = parts.last.map { .key($0, modifiers: modifiers) }
        default:
            return .skip(.cdp, "\(args.operation.rawValue) is not sent over CDP")
        }
        return input.map { .send(.cdp, PageInput.tool, $0.wire) } ?? .skip(.cdp, "the point is outside the window capture")
    }

    static func request(_ args: DesktopArguments, observation: DesktopObservation, captureID: String, sessionID: String) throws -> (tool: String, arguments: [String: JSONValue]) {
        let window = observation.window
        var wire: [String: JSONValue] = ["pid": .number(Double(window.pid)), "window_id": .number(Double(window.id)),
            "session": .string(sessionID), "delivery_mode": .string("background")]
        func number(_ value: Int) -> JSONValue { .number(Double(value)) }
        let target: JSONValue = .object(["kind": .string("window"), "pid": .number(Double(window.pid)), "window_id": number(window.id)])
        switch args.operation {
        case .click, .doubleClick, .rightClick:
            return ("click", ["target": target, "session": .string(sessionID), "delivery_mode": .string("background"),
                "x": number(args.x), "y": number(args.y), "capture_id": .string(captureID),
                "button": .string(args.operation == .rightClick ? "right" : "left"), "count": number(args.operation == .doubleClick ? 2 : 1)])
        case .typeText:
            wire["text"] = .string(args.text)
            if args.mark > 0 || args.x != 0 || args.y != 0 { wire["x"] = number(args.x); wire["y"] = number(args.y) }
            return ("type_text", wire)
        case .key:
            _ = try DesktopKey.parse(args.text)
            let parts = args.text.lowercased().split(separator: "+").map(String.init)
            wire["key"] = .string(parts.last ?? "")
            wire["modifiers"] = .array(parts.dropLast().map { .string($0 == "command" ? "cmd" : $0 == "control" ? "ctrl" : $0) })
            return ("press_key", wire)
        case .scroll:
            wire["direction"] = .string(args.amount > 0 ? "down" : "up")
            wire["amount"] = number(max(1, min(20, abs(args.amount) / 40)))
            wire["x"] = number(args.x); wire["y"] = number(args.y)
            return ("scroll", wire)
        case .drag:
            wire["from_x"] = number(args.x); wire["from_y"] = number(args.y)
            wire["to_x"] = number(args.endX); wire["to_y"] = number(args.endY)
            return ("drag", wire)
        case .move:
            return ("move_cursor", ["target": target, "session": .string(sessionID), "x": number(args.x), "y": number(args.y)])
        default: throw SoftFailure("This operation does not dispatch background input.")
        }
    }

    nonisolated static func safeKeyboardTarget(focused: UINode?, underPoint: [UINode]?) -> Bool {
        if let underPoint {
            guard !underPoint.contains(where: \.isSecure) else { return false }
            return underPoint.contains { [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains($0.role) }
        }
        return focused.map { !$0.isSecure } ?? false
    }

    static func frame(_ value: JSONValue?) -> CGRect? {
        guard let x = value?["x"]?.double, let y = value?["y"]?.double,
              let width = (value?["width"] ?? value?["w"])?.double, let height = (value?["height"] ?? value?["h"])?.double,
              [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

extension JSONValue {
    var double: Double? { if case .number(let value) = self { value } else { nil } }
    var integer: Int? {
        guard let value = double, value.isFinite, value.rounded() == value,
              value > Double(Int.min), value < Double(Int.max) else { return nil }
        return Int(value)
    }
}
