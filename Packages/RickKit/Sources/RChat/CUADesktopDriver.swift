import AppKit
import ApplicationServices
import ImageIO

/// Window-local screenshots and background-only input. Refusals never escalate to foreground HID.
@MainActor
final class CUADesktopDriver: DesktopDriving {
    private let client: any CUACalling
    private let sessionID = UUID().uuidString
    private var finished = false
    private var captured: (window: DesktopWindow, image: CGImage, id: String)?

    init(client: any CUACalling) { self.client = client }
    func finish() { finished = true; captured = nil; Task { await client.close() } }

    private func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        let result = try await client.call(tool, arguments)
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        try Self.requireSuccess(result)
        return result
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
        return DesktopObservation(window: current, image: image, captureFrame: current.frame, elements: elements)
    }

    func perform(_ args: DesktopArguments, observation: DesktopObservation) async throws {
        try Task.checkCancellation()
        guard !finished, let capture = captured, capture.window == observation.window, capture.image === observation.image else {
            throw SoftFailure("The background capture is stale. Observe again before acting.")
        }
        try DesktopSession.validate(args, observation: observation)
        guard let window = try await windows(bundleID: observation.window.bundleID).first(where: { $0.id == observation.window.id }),
              window.pid == observation.window.pid, window.frame == observation.window.frame else {
            throw SoftFailure("The target window moved, resized or changed owner. Observe again.")
        }
        if args.operation == .typeText || args.operation == .key {
            let point: CGPoint? = args.operation == .typeText && (args.mark > 0 || args.x != 0 || args.y != 0)
                ? try DesktopCoordinates(frame: observation.captureFrame, width: observation.image.width, height: observation.image.height).point(x: args.x, y: args.y) : nil
            let safe = try await bounded(1.5) {
                let backend = SystemComputerBackend()
                guard backend.permissions.accessibility else { return false }
                if let point {
                    var nodes: [UINode] = []
                    var budget = WalkBudget(seconds: 1, maxNodes: 1500)
                    ElementSearch.walk(backend.root(pid: window.pid), budget: &budget) { _, _, node in
                        if node.frame?.contains(point) == true { nodes.append(node) }
                    }
                    return Self.safeKeyboardTarget(focused: nil, underPoint: nodes)
                }
                return Self.safeKeyboardTarget(focused: backend.focused(pid: window.pid)?.node(), underPoint: nil)
            }
            guard safe == true else { throw SoftFailure("Keyboard input refused: its exact field is secure or could not be checked through Accessibility. Ask the user to complete sign-in, then observe again.") }
        }
        captured = nil // A failed or cancelled dispatch must not reuse the previous capability.
        if args.operation == .wait { try await Task.sleep(for: .milliseconds(args.amount)); return }
        let request = try Self.request(args, observation: observation, captureID: capture.id, sessionID: sessionID)
        _ = try await call(request.tool, request.arguments)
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
