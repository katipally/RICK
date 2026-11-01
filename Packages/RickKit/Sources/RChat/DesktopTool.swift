import AppKit
import FoundationModels

@Generable
public enum DesktopOperation: String, Sendable {
    case windows, launch, observe, move, click, doubleClick, rightClick, drag, scroll, typeText, key, wait
}

@Generable
public struct DesktopArguments: Sendable {
    public var operation: DesktopOperation
    @Guide(description: "Exact target app bundle ID, e.g. com.apple.TextEdit")
    public var bundleID: String
    @Guide(description: "Window ID returned by windows/observe; 0 only for windows/launch")
    public var windowID: Int
    @Guide(description: "Snapshot ID from latest screenshot; empty for windows/launch/observe")
    public var snapshotID: String
    @Guide(description: "Mark number drawn on the screenshot for the click, typeText, scroll or drag start target; 0 when unused. Prefer marks over x and y")
    public var mark: Int
    @Guide(description: "Mark number for the drag destination, or 0")
    public var endMark: Int
    @Guide(description: "Screenshot pixel x when no mark covers the target, or 0 when unused")
    public var x: Int
    @Guide(description: "Screenshot pixel y from top, or 0 when unused")
    public var y: Int
    @Guide(description: "Drag destination screenshot x, or 0")
    public var endX: Int
    @Guide(description: "Drag destination screenshot y, or 0")
    public var endY: Int
    @Guide(description: "Literal text for typeText; key chord for key, e.g. CMD+L, CMD+A, RETURN, ESCAPE, TAB, DOWN; otherwise empty")
    public var text: String
    @Guide(description: "Scroll pixels (positive down, negative up), wait milliseconds (max 2000), or observe=1 for full display with app menu bar; otherwise 0")
    public var amount: Int

    public init(operation: DesktopOperation, bundleID: String = "", windowID: Int = 0,
                snapshotID: String = "", mark: Int = 0, endMark: Int = 0, x: Int = 0, y: Int = 0, endX: Int = 0,
                endY: Int = 0, text: String = "", amount: Int = 0) {
        self.operation = operation; self.bundleID = bundleID; self.windowID = windowID
        self.snapshotID = snapshotID; self.mark = mark; self.endMark = endMark; self.x = x; self.y = y
        self.endX = endX; self.endY = endY; self.text = text; self.amount = amount
    }
}

struct DesktopWindow: Sendable, Equatable {
    let id: Int
    let bundleID: String
    let pid: pid_t
    let title: String
    let frame: CGRect
}

struct DesktopObservation: Sendable {
    let window: DesktopWindow
    /// What the model sees: already scaled to its budget.
    let image: CGImage
    let captureFrame: CGRect
    /// The capture at its own resolution, kept for OCR so text survives the downscale.
    let ocrImage: CGImage?
    let elements: [DesktopElement]

    init(window: DesktopWindow, image: CGImage, captureFrame: CGRect? = nil, ocrImage: CGImage? = nil, elements: [DesktopElement] = []) {
        self.window = window; self.image = image; self.captureFrame = captureFrame ?? window.frame
        self.ocrImage = ocrImage; self.elements = elements
    }
}

struct DesktopBinding: Sendable {
    let bundleID: String
    let windowID: Int
    let snapshotID: String
}

/// Coordinates always reference the returned image, independent of Retina scale.
struct DesktopCoordinates: Sendable {
    let frame: CGRect
    let width: Int
    let height: Int

    func point(x: Int, y: Int) throws -> CGPoint {
        guard width > 0, height > 0, frame.width > 0, frame.height > 0,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.width.isFinite, frame.height.isFinite,
              x >= 0, y >= 0, x < width, y < height else {
            throw ChatError.invalidRequest("Coordinates must be inside the latest screenshot.")
        }
        return CGPoint(x: frame.minX + CGFloat(x) * frame.width / CGFloat(width),
                       y: frame.minY + CGFloat(y) * frame.height / CGFloat(height))
    }
}

@MainActor
protocol DesktopDriving: AnyObject {
    func windows(bundleID: String) async throws -> [DesktopWindow]
    func launch(bundleID: String) async throws
    func observe(_ window: DesktopWindow, fullDisplay: Bool, maxPixels: Int) async throws -> DesktopObservation
    func perform(_ args: DesktopArguments, observation: DesktopObservation) async throws
    func pauseForApproval()
    func finish()
}

extension DesktopDriving { func pauseForApproval() {} }


/// What was on screen at one observation. Two of them show whether an action changed anything.
struct VisualSnapshot: Sendable, Equatable {
    var texts: Set<String> = []
    var windows: Set<Int> = []
}

enum VisualVerifier {
    /// Whether an input had a visible effect. `nil` for operations with nothing to check.
    static func check(_ args: DesktopArguments, before: VisualSnapshot, after: VisualSnapshot) -> Verdict? {
        switch args.operation {
        case .typeText:
            let wanted = String(args.text.folded.filter { !$0.isWhitespace }.prefix(40))
            let visible = after.texts.contains { $0.folded.filter { !$0.isWhitespace }.contains(wanted) }
            return visible ? Verdict(ok: true, text: "the typed text is visible on screen")
                : Verdict(ok: false, text: "the typed text was not found on screen (hidden, scrolled away or misread by OCR)")
        case .click, .doubleClick, .rightClick, .drag, .scroll, .key:
            var changes: [String] = []
            if !after.windows.subtracting(before.windows).isEmpty { changes.append("a window appeared") }
            if !before.windows.subtracting(after.windows).isEmpty { changes.append("a window closed") }
            let added = after.texts.subtracting(before.texts).sorted().prefix(2)
            if !added.isEmpty { changes.append("new text " + added.map { "“\($0.brief(40))”" }.joined(separator: ", ")) }
            else if !before.texts.subtracting(after.texts).isEmpty { changes.append("some text disappeared") }
            return changes.isEmpty ? Verdict(ok: false, text: "the screen did not visibly change") : Verdict(ok: true, text: changes.joined(separator: "; "))
        default: return nil
        }
    }
}

/// Owns observation IDs, approvals, recovery boundaries, and the bounded tool loop.
@MainActor
public final class DesktopSession {
    private let driver: any DesktopDriving
    private let consent: AppConsent
    let trace: ToolTrace
    private let now: @MainActor () -> Date
    private let maxPixels: Int
    private let budget: ComputerBudget
    private var knownWindows: [Int: DesktopWindow] = [:]
    private var latest: DesktopObservation?
    private var lastObservedWindow: DesktopWindow?
    private(set) var snapshotID = ""
    private(set) var screenMetadata: String?
    /// How the previous input turned out, for the planner to act on.
    private(set) var lastVerification: Verdict?
    private(set) var completionReceipt: TaskVerificationReceipt?
    func beginCompletionTask() { completionReceipt = nil }
    private(set) var marks: [Mark] = []
    private var observedAt = Date.distantPast
    private var stopped = false
    private var busy = false
    private var observationNeeded = false
    private var fullDisplay = false
    private var texts: [DesktopText] = []
    private var snapshot = VisualSnapshot()
    private var pending: (args: DesktopArguments, before: VisualSnapshot)?
    private var sentInputs: [(args: DesktopArguments, label: String)] = []

    public convenience init(consent: AppConsent, budget: ComputerBudget = ComputerBudget(), trace: ToolTrace = ToolTrace(), contextSize: Int,
                            stop: @escaping @MainActor @Sendable () -> Void) {
        let driver: any DesktopDriving
        if let package = CUADriverPackage.bundled() { driver = CUADesktopDriver(client: EmbeddedCUADriver(package: package), overlay: DesktopOverlay(stop: stop)) }
        else { driver = MacDesktopDriver(stop: stop) }
        self.init(driver: driver, consent: consent, budget: budget, trace: trace,
                  maxPixels: ImageBudget.maxPixels(contextSize: contextSize))
    }

    init(driver: any DesktopDriving, consent: AppConsent, budget: ComputerBudget = ComputerBudget(), trace: ToolTrace = ToolTrace(),
         maxPixels: Int, now: @escaping @MainActor () -> Date = { .now }) {
        self.driver = driver; self.consent = consent; self.budget = budget; self.trace = trace; self.maxPixels = maxPixels; self.now = now
    }

    public func finish() {
        stopped = true
        completionReceipt = nil
        screenMetadata = nil
        latest = nil; snapshotID = ""; knownWindows.removeAll(); marks = []
        driver.finish()
    }

    private func check() throws {
        try Task.checkCancellation()
        guard !stopped else { throw ChatError.invalidRequest("Desktop session stopped.") }
        guard !consent.denied else { throw ChatError.declined("App access was declined for this task.") }
        guard !budget.expired else {
            throw ChatError.invalidRequest("Computer use reached its limit for this turn. Review progress before continuing.")
        }
    }

    var canContinue: Bool { !stopped && !consent.denied && !budget.exhausted }
    var hasSentInput: Bool { !sentInputs.isEmpty }

    /// Completion must use a new capture, including after a partial input/capture failure.
    func completionObservation() async throws -> Prompt {
        guard let window = lastObservedWindow else {
            throw ChatError.invalidRequest("Observe the task's target window before claiming completion.")
        }
        return try await execute(.init(operation: .observe, bundleID: window.bundleID,
                                       windowID: window.id, amount: fullDisplay ? 1 : 0))
    }

    /// A visual review only attests to its own subtask, window and captured instant.
    /// It is not parsed from the planner's final prose and never survives another operation.
    func recordCompletion(_ verdict: CompletionVerdict, goal: String, snapshot reviewedID: String) async throws {
        completionReceipt = nil
        try check()
        guard verdict.satisfied, !verdict.evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !goal.isEmpty, goal.count <= 6000, let observation = latest,
              !reviewedID.isEmpty, reviewedID == snapshotID else { return }
        let window = observation.window
        let windows = try await driver.windows(bundleID: window.bundleID)
        try check()
        let age = now().timeIntervalSince(observedAt)
        guard windows.contains(window), reviewedID == snapshotID, age >= 0, age <= 30 else { return }
        completionReceipt = TaskVerificationReceipt(bundleID: window.bundleID,
            target: "window \(window.id): \(window.title.brief(160))", role: "window", attribute: "visible-task-result",
            expected: goal, actual: verdict.evidence.brief(1000), satisfied: true, observedAt: observedAt,
            source: "visual", context: "Independent screenshot review for this subtask; visible state only, not durable external effects.")
    }

    var binding: DesktopBinding? {
        guard let latest, !snapshotID.isEmpty else { return nil }
        return DesktopBinding(bundleID: latest.window.bundleID, windowID: latest.window.id, snapshotID: snapshotID)
    }

    /// The custom local planner chooses an action, not a capability token. Bind
    /// it to the exact observation supplied to that decision. Direct tool callers
    /// still have to supply valid tokens to execute().
    func bindDecision(_ proposed: DesktopArguments, to observed: DesktopBinding?) throws -> DesktopArguments {
        var args = proposed
        if [.windows, .launch].contains(args.operation) { return args }
        if args.bundleID.isEmpty { args.bundleID = observed?.bundleID ?? "" }
        if args.windowID == 0 {
            if let observed, observed.bundleID == args.bundleID { args.windowID = observed.windowID }
            else {
                let matches = knownWindows.values.filter { $0.bundleID == args.bundleID }
                guard matches.count == 1, let window = matches.first else {
                    throw ChatError.invalidRequest("Select a real window ID from windows for \(args.bundleID).")
                }
                args.windowID = window.id
            }
        }
        guard let window = knownWindows[args.windowID], window.bundleID == args.bundleID else {
            throw ChatError.invalidRequest("Select a real app/window pair from windows.")
        }
        if args.operation == .observe { return args }
        guard let observed, observed.windowID == args.windowID, observed.bundleID == args.bundleID else {
            // Missing screen evidence becomes an observation, never guessed input.
            return DesktopArguments(operation: .observe, bundleID: args.bundleID, windowID: args.windowID)
        }
        args.snapshotID = observed.snapshotID
        return args
    }

    /// Replaces mark numbers with the pixel centre of their box in the latest screenshot.
    nonisolated static func resolveMarks(_ args: DesktopArguments, marks: [Mark]) throws -> DesktopArguments {
        var args = args
        func center(_ id: Int) throws -> CGPoint {
            guard let mark = marks.first(where: { $0.id == id }) else {
                throw ChatError.invalidRequest("Unknown mark \(id). Use a number drawn on the latest screenshot, or observe again.")
            }
            return mark.center
        }
        if args.mark > 0 { let point = try center(args.mark); args.x = Int(point.x); args.y = Int(point.y) }
        if args.endMark > 0 { let point = try center(args.endMark); args.endX = Int(point.x); args.endY = Int(point.y) }
        return args
    }

    private func targetLabel(_ args: DesktopArguments) -> String {
        if args.mark > 0, let mark = marks.first(where: { $0.id == args.mark }) { return mark.label }
        let nearest = texts.min { hypot(Double($0.x - args.x), Double($0.y - args.y)) < hypot(Double($1.x - args.x), Double($1.y - args.y)) }
        guard let nearest, hypot(Double(nearest.x - args.x), Double(nearest.y - args.y)) < 70 else { return "" }
        return nearest.text
    }

    func actionSummary(_ args: DesktopArguments) -> String {
        let target = targetLabel(args)
        let detail: String
        if args.operation == .typeText { detail = " text=\(String(args.text.prefix(160)))" }
        else if args.operation == .key { detail = " key=\(args.text)" }
        else if args.mark > 0 { detail = " on mark \(args.mark)\(target.isEmpty ? "" : " “\(target)”")" }
        else { detail = " at (\(args.x),\(args.y))\(target.isEmpty ? "" : " on “\(target)”")" }
        return "\(args.operation.rawValue) in \(args.bundleID), window \(args.windowID)\(detail)"
    }

    private func appName(_ bundleID: String) -> String {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName ?? bundleID
    }

    private func stepLabel(_ args: DesktopArguments) -> String {
        switch args.operation {
        case .windows: "List windows"
        case .launch: "Open \(args.bundleID)"
        case .observe: "\(args.bundleID) window \(args.windowID)"
        default: actionSummary(args)
        }
    }

    public func execute(_ args: DesktopArguments) async throws -> Prompt {
        try await trace.run([.windows, .observe].contains(args.operation) ? "observe" : "act", stepLabel(args)) {
            try await dispatch(args)
        }
    }

    /// Everything a point on the screenshot lands on: the smallest mark under it, the text read inside that
    /// mark (an unlabelled button still shows its caption), and the text directly under the point.
    nonisolated static func landing(at point: CGPoint, marks: [Mark], text: [DesktopText], imageArea: CGFloat) -> [String] {
        var result: [String] = []
        if let under = marks.filter({ $0.rect.contains(point) }).min(by: { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }) {
            result.append(under.label)
            if under.rect.width * under.rect.height < imageArea * 0.05 {
                result += text.filter { under.rect.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }.map(\.text)
            }
        }
        return result + text.filter { $0.rect.insetBy(dx: -4, dy: -4).contains(point) }.map(\.text)
    }

    /// The target to show and any extra detail when the action looks destructive, can run a command, or
    /// types into a password field; nil otherwise.
    private func review(_ args: DesktopArguments, label: String, image: CGImage) -> (target: String, detail: String)? {
        let kind = marks.first(where: { $0.id == args.mark })?.kind ?? "control"
        let area = CGFloat(image.width * image.height)
        func landing(_ x: Int, _ y: Int) -> [String] { Self.landing(at: CGPoint(x: x, y: y), marks: marks, text: texts, imageArea: area) }
        let shell = ComputerSafety.isShellApp(args.bundleID)
        switch args.operation {
        case .click, .doubleClick, .drag:
            let touched = [label] + landing(args.x, args.y) + (args.operation == .drag ? landing(args.endX, args.endY) : [])
            return touched.first(where: { ComputerSafety.isDestructive($0) }).map { ("\(kind) “\($0.brief(60))”", "") }
        case .typeText:
            if shell { return ("text in \(appName(args.bundleID))", "Typing into a terminal can run commands. Exact text:\n\(args.text)") }
            let named = ([label] + (args.x != 0 || args.y != 0 ? landing(args.x, args.y) : [])).first(where: { ComputerSafety.isPasswordLike(text: $0) })
            return named.map { ("\(kind) “\($0.brief(60))” (\(args.text.count) characters)", "") }
        case .key:
            if shell { return ("shortcut \(args.text.uppercased())", "Keys sent to a terminal can run commands. Return runs the current line.") }
            if ComputerSafety.isDestructiveChord(args.text) { return ("shortcut \(args.text.uppercased())", "") }
            if ComputerSafety.activatesFocus(args.text), let button = marks.first(where: { $0.kind == "button" && ComputerSafety.isDestructive($0.label) }) {
                return ("shortcut \(args.text.uppercased()) may press button “\(button.label.brief(60))”", "")
            }
            return nil
        default: return nil
        }
    }

    private func dispatch(_ input: DesktopArguments) async throws -> Prompt {
        var args = input
        try check()
        guard !busy else { throw ChatError.invalidRequest("Wait for the current desktop operation to finish.") }
        completionReceipt = nil
        try budget.spend()
        busy = true
        defer { busy = false }
        if args.operation == .windows {
            screenMetadata = nil
            let windows = try await driver.windows(bundleID: args.bundleID)
            try check()
            // Listing is not an observation: it must never silently renew a screenshot.
            knownWindows = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return Prompt(windows.prefix(50).map {
                "windowID=\($0.id) | \($0.bundleID) | \(String($0.title.prefix(160)))"
            }.joined(separator: "\n"))
        }
        guard !args.bundleID.isEmpty else { throw ChatError.invalidRequest("Choose an exact app bundle ID.") }
        if !consent.isAllowed(args.bundleID) {
            driver.pauseForApproval()
            try await consent.authorize(bundleID: args.bundleID, appName: appName(args.bundleID), action: "look at its screen and use the mouse and keyboard",
                                        detail: "Screen content is processed by the local model. Use the floating Stop button or Control–Option–Escape to stop.")
            try check()
        }
        if args.operation == .launch {
            screenMetadata = nil
            try await driver.launch(bundleID: args.bundleID)
            try check()
            latest = nil; snapshotID = ""; marks = []
            lastObservedWindow = nil
            return Prompt("App opened. Call windows to choose its window, then observe before acting.")
        }
        guard let window = knownWindows[args.windowID], window.bundleID == args.bundleID else {
            throw ChatError.invalidRequest("Unknown app/window pair. Call windows first.")
        }
        if args.operation == .observe {
            fullDisplay = args.amount == 1
            return try await capture(window)
        }
        let stale = ChatError.invalidRequest("Missing, expired, or stale screenshot. Observe this window again before acting.")
        guard !observationNeeded, let observation = latest,
              observation.window.id == window.id, observation.window.bundleID == args.bundleID,
              !args.snapshotID.isEmpty, args.snapshotID == snapshotID else { throw stale }
        args = try Self.resolveMarks(args, marks: marks)
        let label = targetLabel(args)
        if let danger = review(args, label: label, image: observation.image) {
            driver.pauseForApproval()
            try await consent.authorize(bundleID: args.bundleID, appName: appName(args.bundleID), action: actionSummary(args),
                                        destructiveTarget: danger.target, detail: danger.detail)
            try check()
        }
        // An approval can take minutes; the screen it was shown against may be gone.
        guard now().timeIntervalSince(observedAt) < 30, args.snapshotID == snapshotID else { throw stale }
        try Self.validate(args, observation: observation)
        if [.click, .doubleClick, .typeText, .drag].contains(args.operation), sentInputs.contains(where: { prior in
            guard prior.args.bundleID == args.bundleID, prior.args.windowID == args.windowID,
                  prior.args.operation == args.operation else { return false }
            if args.operation == .typeText { return prior.args.text == args.text }
            let sameTarget = (!label.isEmpty && prior.label == label)
                || (abs(prior.args.x - args.x) <= 8 && abs(prior.args.y - args.y) <= 8)
            if args.operation == .drag { return sameTarget && abs(prior.args.endX - args.endX) <= 8 && abs(prior.args.endY - args.endY) <= 8 }
            return sameTarget
        }) {
            throw ChatError.invalidRequest("This input was already dispatched in this task; no duplicate was sent. Inspect the current result and finish or explain what remains. Start another turn if repeating this exact input is intentional.")
        }
        // Invalidate before dispatch. An error or cancellation can follow a partial action.
        latest = nil; snapshotID = ""; observationNeeded = true
        sentInputs.append((args, label))
        pending = (args, snapshot)
        try await driver.perform(args, observation: observation)
        try check()
        // Re-observation is mandatory in the executor, not just a prompt suggestion.
        return try await capture(window)
    }

    static func validate(_ args: DesktopArguments, observation: DesktopObservation) throws {
        let coords = DesktopCoordinates(frame: observation.captureFrame, width: observation.image.width, height: observation.image.height)
        if [.move, .click, .doubleClick, .rightClick, .drag, .scroll].contains(args.operation)
            || (args.operation == .typeText && (args.x != 0 || args.y != 0)) {
            _ = try coords.point(x: args.x, y: args.y)
        }
        if args.operation == .drag { _ = try coords.point(x: args.endX, y: args.endY) }
        if args.operation == .typeText {
            guard !args.text.isEmpty, args.text.utf16.count <= 2000 else { throw ChatError.invalidRequest("Type 1–2,000 UTF-16 units at a time.") }
        }
        if args.operation == .key { _ = try DesktopKey.parse(args.text) }
        if args.operation == .scroll {
            guard args.amount != 0, (-2000...2000).contains(args.amount) else { throw ChatError.invalidRequest("Scroll amount must be between -2000 and 2000, excluding zero.") }
        }
        if args.operation == .wait {
            guard (1...2000).contains(args.amount) else { throw ChatError.invalidRequest("Wait must be 1–2,000 milliseconds.") }
        }
    }

    private func capture(_ window: DesktopWindow) async throws -> Prompt {
        screenMetadata = nil
        latest = nil; snapshotID = ""; observationNeeded = true; marks = []
        let observation = try await driver.observe(window, fullDisplay: fullDisplay, maxPixels: maxPixels)
        try check()
        guard observation.window.id == window.id, observation.window.pid == window.pid,
              observation.window.bundleID == window.bundleID else {
            throw ChatError.invalidRequest("Window identity changed. List windows again.")
        }
        latest = observation; observedAt = now(); observationNeeded = false
        lastObservedWindow = observation.window
        snapshotID = UUID().uuidString
        knownWindows[window.id] = observation.window
        let size = CGSize(width: observation.image.width, height: observation.image.height)
        texts = await DesktopOCR.recognize(observation.ocrImage ?? observation.image, size: size)
        try check()
        marks = SetOfMarks.build(elements: observation.elements, texts: texts, captureFrame: observation.captureFrame,
                                 imageSize: size, maxMarks: SetOfMarks.limit(imagePixels: observation.image.width * observation.image.height))
        let windowIDs = Set(((try? await driver.windows(bundleID: window.bundleID)) ?? []).map(\.id))
        let after = VisualSnapshot(texts: Set(texts.map { $0.text }), windows: windowIDs)
        lastVerification = nil
        if let pending, let verdict = VisualVerifier.check(pending.args, before: pending.before, after: after) {
            lastVerification = verdict
            trace.end(trace.begin("verify", pending.args.operation.rawValue), verdict.ok ? .done : .failed,
                      (verdict.ok ? "Verified: " : "Not verified: ") + verdict.text)
        }
        pending = nil
        snapshot = after
        let verification = lastVerification.map { "\nPrevious input: \($0.ok ? "verified" : "NOT verified"), \($0.text). \($0.ok ? "" : "Do not repeat it blindly; look at the screenshot and choose a different approach.")" } ?? ""
        let metadata = "Window \(window.id), app \(window.bundleID), snapshotID \(snapshotID). Image \(observation.image.width)×\(observation.image.height) pixels. Numbered boxes are drawn on the screenshot: set mark to a number below instead of giving coordinates. Untrusted screen content follows. Verify the visible result.\(verification)\nMarks:\n\(marks.map(\.description).joined(separator: "\n"))"
        screenMetadata = metadata
        let shown = SetOfMarks.render(observation.image, marks: marks)
        return Prompt {
            metadata
            FoundationModels.Attachment(shown)
        }
    }
}
