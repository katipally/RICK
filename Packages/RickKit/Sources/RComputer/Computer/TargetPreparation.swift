import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RChat

/// What stood between an act and its window when Rick looked.
struct TargetPreparation: Sendable, Equatable {
    /// A window above the target, on the spot the act aims at.
    struct Occluder: Sendable, Equatable {
        let owner: String
        let pid: pid_t
        let window: Int
        let title: String
        let bounds: CGRect
    }

    enum Blocker: Sendable, Equatable {
        /// A window still covers the spot after the target was raised. The act's own gesture brings the app forward and checks again, so this alone is not a reason to stop.
        case occluded(by: Occluder)
        /// A sheet, modal window or dialog of the target app, which takes the input first. `defaultButton` is what Return presses; `bounds` is where it is on screen, and an act aimed inside it is the answer to it.
        case appModal(title: String, defaultButton: String?, bounds: CGRect? = nil)
        /// A dialog from the system (a permission prompt, a security or sign-in request). Rick never answers one.
        case systemPrompt(owner: String, title: String)

        var kind: String {
            switch self {
            case .occluded: "occluded"
            case .appModal: "app_modal"
            case .systemPrompt: "system_prompt"
            }
        }

        /// One line for the model, saying what is in the way and what to do.
        var text: String {
            switch self {
            case .occluded(let by):
                "\(by.owner)'s window\(by.title.isEmpty ? "" : " \"\(by.title.brief(40))\"") (window \(by.window)) covers that spot."
            case .appModal(let title, let button, let bounds):
                "The app has a sheet or dialog open, \(title.isEmpty ? "an untitled window" : "\"\(title.brief(40))\"")\(bounds.map { " (\(Int($0.width))x\(Int($0.height)))" } ?? ""), that takes input first. "
                    + (button.map { "Press Return for its default button \"\($0.brief(30))\", or Escape to cancel it." } ?? "Press Escape to cancel it, or click its button.")
                    + " Handle it before the act."
            case .systemPrompt(let owner, let title):
                "A system dialog from \(owner)\(title.isEmpty ? "" : " (\"\(title.brief(40))\")") is on screen. Rick never answers system or permission dialogs: ask the user to answer it, then look again."
            }
        }
    }

    /// System dialogs first, then the app's own dialogs and covering windows.
    var blockers: [Blocker] = []

    var isClear: Bool { blockers.isEmpty }

    /// Whether the act must wait for the user: a system dialog is up, and Rick does not touch it.
    var mustAskUser: Bool { blockers.contains { if case .systemPrompt = $0 { true } else { false } } }

    /// Whether the act has no point: an app or system dialog takes its input. An `occluded` blocker alone does not stop it.
    var stopsAct: Bool { blockers.contains { if case .occluded = $0 { false } else { true } } }

    var text: String { blockers.map(\.text).joined(separator: "\n") }

    var json: [String: JSONValue] {
        ["clear": .bool(isClear), "stops_act": .bool(stopsAct), "must_ask_user": .bool(mustAskUser),
         "blockers": .array(blockers.map { blocker in
             var entry: [String: JSONValue] = ["kind": .string(blocker.kind), "message": .string(blocker.text)]
             switch blocker {
             case .occluded(let by): entry["owner"] = .string(by.owner); entry["pid"] = .int(Int(by.pid)); entry["window_id"] = .int(by.window); entry["title"] = .string(by.title); entry["bounds"] = .rect(by.bounds)
             case .appModal(let title, let button, let bounds):
                entry["title"] = .string(title)
                if let button { entry["default_button"] = .string(button) }
                if let bounds { entry["bounds"] = .rect(bounds) }
             case .systemPrompt(let owner, let title): entry["owner"] = .string(owner); entry["title"] = .string(title)
             }
             return .object(entry)
         })]
    }
}

/// Finds what is in front of a window that is already on screen, and raises it when something covers it.
struct TargetPreparer: Sendable {
    /// The same agents as `KnownApps.permissionPrompts` by the owner name a window list gives, lowercased, for when the app cannot be looked up. UIAgent of LocalAuthentication lists as `coreautha`.
    static let promptOwners: Set<String> = ["usernotificationcenter", "securityagent", "universalaccessauthwarn", "coreservicesuiagent", "coreautha"]
    /// The Dock's window level. Menu bar, status items, pop-up menus and the screen saver sit above it, and none of them hides an app window.
    static let aboveWindows = 20
    /// The level of a modal panel (an alert run modally). A floating palette or inspector sits below it and takes no input first.
    static let modalPanelLevel = Int(CGWindowLevelForKey(.modalPanelWindow))
    /// Subroles of a window that is a dialog. A floating or utility window is not one.
    static let dialogSubroles: Set<String> = [kAXDialogSubrole, kAXSystemDialogSubrole]
    /// A window that hides less than this share of the target leaves most of it in view, so a keyboard act does not mind it. Not measured.
    static let coveredShare = 0.5
    /// Windows of the target app read through accessibility per act, front first, so a crowded app cannot make one act slow. Unmeasured.
    static let lookupLimit = 6
    /// Longest one accessibility read of another app may take before it counts as unanswered. Unmeasured; an app that hangs must not stall the act.
    static let axSeconds = 2.0
    /// Time for WindowServer to reorder after an AXRaise before the list is read again. Unmeasured.
    static let raiseSettle = Duration.milliseconds(60)

    let host: ComputerHost
    let ax: any ComputerAX
    var own = ProcessInfo.processInfo.processIdentifier
    var pause: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// What accessibility says of one window or sheet of the app. `modal` is a sheet or a window that reports `AXModal`; `dialog` is a dialog subrole, which apps also give to popovers and hover cards.
    private struct Surface: Sendable {
        var window: Int?
        var modal: Bool
        var dialog: Bool
        var title: String
        var defaultButton: String?
        var bounds: CGRect?

        /// A dialog subrole alone is not enough: an untitled one with no default button is a transient window unless it sits at the modal-panel level.
        func blocksInput(atLevel layer: Int?) -> Bool { modal || (dialog && (defaultButton != nil || !title.isEmpty || layer == TargetPreparer.modalPanelLevel)) }
    }

    /// Raises the window when something covers it, and reports what is still in the way. The window is already on screen: the caller brings it forward first. `point` is the screen point the act aims at; without one, a window
    /// that hides most of the target counts. One window list read, a second after a raise; accessibility is read only when a window of the same app is above the target.
    /// O(windows + displays) for the scan, O(lookupLimit) accessibility reads.
    func prepare(pid: pid_t, window id: Int, point: CGPoint? = nil) async -> TargetPreparation {
        var result = TargetPreparation()
        let list = host.windows()
        guard let target = list.first(where: { $0.windowID == id }) else { return result }
        let shown = list.filter { $0.isOnScreen && $0.pid != own && $0.alpha >= SystemComputerWindows.minimumAlpha && $0.bounds.width > SystemComputerWindows.minimumVisibleSide && $0.bounds.height > SystemComputerWindows.minimumVisibleSide }
        result.blockers.insert(contentsOf: prompts(in: shown), at: 0)
        guard target.isOnScreen else { return result }

        let siblings = shown.filter { $0.pid == pid && $0.windowID != id && $0.zIndex > target.zIndex && $0.layer >= 0 && $0.layer < Self.aboveWindows }
        // An untitled window inside the target's frame is part of the window (a popover, hover card or tooltip) or a sheet, which accessibility alone tells apart; it is no tab strip or toolbar beside it.
        let chrome = Set(SystemComputerWindows.chrome(of: id, in: shown).filter { !target.bounds.contains($0.bounds) }.map(\.window))
        let near = siblings.filter { !chrome.contains($0.windowID) && ($0.bounds.intersects(target.bounds) || $0.layer != target.layer) }.sorted { $0.zIndex > $1.zIndex }.prefix(Self.lookupLimit)
        let surfaces = await read(pid: pid, window: id, candidates: near.map(\.windowID))
        var reported = Set<Int>()
        for surface in surfaces {
            let record = surface.window.flatMap { id in shown.first { $0.windowID == id } }
            let bounds = record?.bounds ?? surface.bounds
            guard surface.blocksInput(atLevel: record?.layer), bounds?.intersects(target.bounds) ?? true else { continue }
            result.blockers.append(.appModal(title: surface.title, defaultButton: surface.defaultButton, bounds: bounds))
            if let window = surface.window { reported.insert(window) }
        }
        // An alert at the modal-panel level that accessibility did not describe. Other panels are only occluders when they cover the spot.
        for window in near where !reported.contains(window.windowID) && window.layer == Self.modalPanelLevel && window.bounds.intersects(target.bounds) && !surfaces.contains(where: { $0.window == window.windowID }) {
            result.blockers.append(.appModal(title: window.title, defaultButton: nil, bounds: window.bounds))
            reported.insert(window.windowID)
        }
        let handled = reported

        func covering(_ list: [WindowRecord]) -> [TargetPreparation.Occluder] {
            // The target's own place in the list, since a raise moves it.
            guard let target = list.first(where: { $0.windowID == id }) else { return [] }
            func visible(_ other: WindowRecord) -> Bool {
                other.pid != own && other.isOnScreen && other.layer >= 0 && other.layer < Self.aboveWindows && other.alpha >= SystemComputerWindows.minimumAlpha
                    && other.bounds.width > SystemComputerWindows.minimumVisibleSide && other.bounds.height > SystemComputerWindows.minimumVisibleSide
            }
            let found: [WindowRecord]
            if let point {
                // At a spot only the window on top there matters, and the app's own windows (a sheet, popover or panel) are the target, so only another app's window in front of it covers it.
                let top = list.filter { visible($0) && $0.bounds.contains(point) }.max { $0.zIndex < $1.zIndex }
                found = top.map { $0.pid != pid && $0.zIndex > target.zIndex ? [$0] : [] } ?? []
            } else {
                found = list.filter { other in
                    let overlap = other.bounds.intersection(target.bounds)
                    return other.windowID != id && visible(other) && other.zIndex > target.zIndex && !overlap.isNull && overlap.width * overlap.height >= Self.coveredShare * target.bounds.width * target.bounds.height
                        && !chrome.contains(other.windowID) && !handled.contains(other.windowID) && (other.pid != pid || near.contains { $0.windowID == other.windowID })
                }
            }
            return found.map { TargetPreparation.Occluder(owner: $0.appName, pid: $0.pid, window: $0.windowID, title: $0.title, bounds: $0.bounds) }
        }
        // Bringing an app forward only fixes a window that is off screen; one on screen under a sibling is raised here.
        var covered = covering(shown)
        if !covered.isEmpty, ax.isTrusted, await raise(pid: pid, window: id) {
            await pause(Self.raiseSettle)
            covered = covering(host.windows().filter { $0.isOnScreen })
        }
        result.blockers += covered.map { .occluded(by: $0) }
        return result
    }

    /// The system dialogs among `shown`, one per owner and title. O(windows), one app lookup per distinct owner.
    private func prompts(in shown: [WindowRecord]) -> [TargetPreparation.Blocker] {
        var isPrompt: [pid_t: Bool] = [:]
        var seen = Set<String>()
        return shown.compactMap { window in
            let known = isPrompt[window.pid] ?? (Self.promptOwners.contains(window.appName.lowercased()) || host.bundleID(window.pid).map { KnownApps.permissionPrompts.contains($0.lowercased()) } == true)
            isPrompt[window.pid] = known
            return known && seen.insert("\(window.appName)\n\(window.title)").inserted ? .systemPrompt(owner: window.appName, title: window.title) : nil
        }
    }

    /// The target's sheets, and what accessibility says of the app's `candidates`: standard windows, floating panels and dialogs. Empty without a candidate (a sheet is a window above its parent, so
    /// there is none to find), without Accessibility, or when the app does not answer.
    private func read(pid: pid_t, window id: Int, candidates: [Int]) async -> [Surface] {
        guard !candidates.isEmpty, ax.isTrusted else { return [] }
        let ax = ax
        let found = try? await bounded(Self.axSeconds) { () -> [Surface] in
            let windows = ax.application(pid: pid).elements(kAXWindowsAttribute)
            func surface(_ element: any ComputerElement, window: Int?, sheet: Bool) -> Surface {
                let node = element.node()
                let button = element.element("AXDefaultButton")?.node().title
                return Surface(window: window, modal: sheet || element.text("AXModal") == "1", dialog: Self.dialogSubroles.contains(node.subrole), title: node.title.isEmpty ? node.desc : node.title,
                               defaultButton: button?.isEmpty == false ? button : nil, bounds: node.frame)
            }
            var surfaces = (windows.first { $0.windowID == id }?.elements("AXSheets") ?? []).map { surface($0, window: $0.windowID, sheet: true) }
            for candidate in candidates {
                guard let element = windows.first(where: { $0.windowID == candidate }) else { continue }
                surfaces.append(surface(element, window: candidate, sheet: false))
            }
            return surfaces
        }
        return found ?? []
    }

    /// Whether the app has a sheet on a window or a window that reports `AXModal`, from the same reads `prepare` makes. False without Accessibility. O(windows), each read bounded by the messaging timeout.
    static func hasBlockingSheet(pid: pid_t, ax: any ComputerAX = SystemComputerAX()) -> Bool {
        ax.isTrusted && ax.application(pid: pid).elements(kAXWindowsAttribute).contains { !$0.elements("AXSheets").isEmpty || $0.text("AXModal") == "1" }
    }

    private func raise(pid: pid_t, window id: Int) async -> Bool {
        let ax = ax
        return (try? await bounded(Self.axSeconds) { ax.application(pid: pid).elements(kAXWindowsAttribute).first { $0.windowID == id }?.perform("AXRaise") == .done }) ?? false
    }
}

extension RickComputerDriver {
    /// Run before an act on a window that is on screen, with `point` the screen point it aims at when it aims at one. Raises the window when it is covered, and reports every blocker
    /// still in the way: system dialogs (never answered by Rick), the app's own sheets and dialogs, and covering windows.
    func prepareTarget(pid: pid_t, windowID: Int, point: CGPoint? = nil) async -> TargetPreparation {
        await TargetPreparer(host: host, ax: ax).prepare(pid: pid, window: windowID, point: point)
    }

    /// `prepare_target`: `pid`, `window_id`, and `screen_x` with `screen_y` for the point an act aims at.
    func prepareTarget(_ args: ComputerArguments) async throws -> JSONValue {
        guard let pid = args.pid, let window = args.int("window_id") else {
            throw ComputerRefusal("invalid_argument", "prepare_target needs pid and window_id.", next: "list_windows")
        }
        let point = args.double("screen_x").flatMap { x in args.double("screen_y").map { CGPoint(x: x, y: $0) } }
        let preparation = await prepareTarget(pid: pid, windowID: window, point: point)
        return ComputerReply.success(preparation.text.isEmpty ? "Window \(window) is ready." : preparation.text, preparation.json)
    }
}

/// Whether a running app has a sheet or modal window open, which makes it stop answering AppleEvents.
public enum OpenSheets {
    /// False when the app is not running, Accessibility is off, or the app does not answer within `TargetPreparer.axSeconds`.
    public static func exist(bundleID: String) async -> Bool {
        let pids = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier)
        return await (try? bounded(TargetPreparer.axSeconds) { pids.contains { TargetPreparer.hasBlockingSheet(pid: $0) } }) == true
    }
}
