import AppKit
import Foundation

/// Delivery routes for one background action, tried in this order. There is no global HID rung:
/// when none applies the action is refused and the model is told why.
enum Rung: String, Sendable, CaseIterable {
    case ax, cdp, windowEvent, pidKey
}

/// What one rung did. `skipped` means nothing was sent, so the next rung may try.
enum RungOutcome: Sendable, Equatable {
    case delivered
    case skipped(String)
}

/// One rung's plan for a request: a driver call, or the reason it cannot apply.
struct RungPlan: Sendable {
    let rung: Rung
    let call: (tool: String, arguments: [String: JSONValue])?
    let skip: String?
    static func send(_ rung: Rung, _ tool: String, _ arguments: [String: JSONValue]) -> RungPlan { RungPlan(rung: rung, call: (tool, arguments), skip: nil) }
    static func skip(_ rung: Rung, _ reason: String) -> RungPlan { RungPlan(rung: rung, call: nil, skip: reason) }
}

struct RungAttempt: Sendable, Equatable {
    let rung: Rung
    let reason: String
}

/// A structured refusal. It names every rung that was considered and why it did not deliver.
struct LadderRefusal: LocalizedError, Sendable, Equatable {
    let operation: String
    let attempts: [RungAttempt]
    /// A rung failed after it may already have sent input, so the screen must be observed before any retry.
    let mayHaveSent: Bool

    var errorDescription: String? {
        let tried = attempts.map { "\($0.rung.rawValue): \($0.reason)" }.joined(separator: "; ")
        let advice = mayHaveSent ? "Input may have been delivered. Observe before trying again; nothing was retried."
            : "Nothing was sent and the app was not brought to the front. Use another route (the computer tool, the browser tool), or ask the user to do this step."
        return "Refused \(operation) in the background. Tried \(tried.isEmpty ? "no route" : tried). \(advice)"
    }
}

enum ActionLadder {
    /// Plans run in rung order whatever order they arrive in. The first rung to deliver wins; a rung that
    /// throws ends the ladder, since its input may already be on its way.
    @MainActor static func run(_ operation: String, plans: [RungPlan],
                               dispatch: @MainActor (String, [String: JSONValue]) async throws -> RungOutcome) async throws -> Rung {
        let order = Rung.allCases
        var attempts: [RungAttempt] = []
        for plan in plans.sorted(by: { order.firstIndex(of: $0.rung)! < order.firstIndex(of: $1.rung)! }) {
            try Task.checkCancellation()
            guard let call = plan.call else { attempts.append(.init(rung: plan.rung, reason: plan.skip ?? "not applicable")); continue }
            do {
                switch try await dispatch(call.tool, call.arguments) {
                case .delivered: return plan.rung
                case .skipped(let reason): attempts.append(.init(rung: plan.rung, reason: reason))
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                attempts.append(.init(rung: plan.rung, reason: "failed: \(error.localizedDescription.prefix(200))"))
                throw LadderRefusal(operation: operation, attempts: attempts, mayHaveSent: true)
            }
        }
        throw LadderRefusal(operation: operation, attempts: attempts, mayHaveSent: false)
    }
}

/// What Rick knows about a target app before it sends anything.
struct AppTraits: Sendable, Equatable {
    var isChromium = false
    var isElectron = false
    var isGame = false
    var isHidden = false
    /// This window belongs to a browser Rick started itself, which is the only kind the `cdp` rung may drive.
    var isOwnBrowser = false
    var windowCount = 1

    /// O(frameworks in the bundle), a handful of stat calls.
    static func of(pid: pid_t, windowCount: Int) -> AppTraits {
        guard let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleURL else { return AppTraits(windowCount: windowCount) }
        let frameworks = (try? FileManager.default.contentsOfDirectory(atPath: bundle.appendingPathComponent("Contents/Frameworks").path)) ?? []
        let electron = frameworks.contains("Electron Framework.framework")
        let chromium = electron || frameworks.contains { name in
            name.hasSuffix(".framework") && FileManager.default.fileExists(
                atPath: bundle.appendingPathComponent("Contents/Frameworks/\(name)/Versions/Current/Resources/chrome_100_percent.pak").path)
        }
        let category = Bundle(url: bundle)?.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String
        return AppTraits(isChromium: chromium, isElectron: electron, isGame: category?.hasSuffix("-games") == true,
                         isHidden: app.isHidden, windowCount: windowCount)
    }
}

/// Failures documented for background input, refused up front with their reason instead of attempted.
enum KnownFailures {
    private static let focusStealing: [(modifiers: Set<String>, key: String)] = [
        (["CMD"], "L"), (["CTRL"], "TAB"), (["CTRL", "SHIFT"], "TAB"), (["CMD", "SHIFT"], "]"), (["CMD", "SHIFT"], "["),
        (["CMD", "OPTION"], "LEFT"), (["CMD", "OPTION"], "RIGHT")]

    /// Why this operation cannot be delivered in the background to this app, or nil.
    static func refusal(_ operation: DesktopOperation, key: String, traits: AppTraits) -> String? {
        if traits.isGame { return "Games and Metal surfaces are out of scope for background control." }
        if traits.isHidden, operation != .observe, operation != .windows, operation != .wait {
            return "The app is hidden. Only safe accessibility actions and one-shot capture work on hidden or minimized windows; ask the user to show it."
        }
        switch operation {
        case .scroll where traits.isElectron:
            return "background_unavailable: Electron apps do not accept background scroll. Use the computer tool, or ask the user to scroll."
        case .drag where traits.isElectron:
            return "background_unavailable: Electron drag works only from the app's own process with its inspector on."
        case .key:
            let parts = key.uppercased().split(separator: "+", omittingEmptySubsequences: false).map { part in
                switch part { case "COMMAND": "CMD"; case "CONTROL": "CTRL"; case "ALT": "OPTION"; default: String(part) }
            }
            guard let name = parts.last else { return nil }
            let modifiers = Set(parts.dropLast())
            let stealsFocus = focusStealing.contains { $0.modifiers == modifiers && $0.key == name }
                || (modifiers == ["CMD"] && name.count == 1 && "123456789".contains(name))
            return stealsFocus ? "\(key) steals focus in the target app (address bar or tab switching), so it cannot be sent in the background." : nil
        default: return nil
        }
    }
}

/// Keys go to the process, so they can land in a sibling window. Refuse unless the app's own focus is this window.
enum KeyFocusGuard {
    static func refusal(target: CGRect, focusedWindow: CGRect?, siblings: Int) -> String? {
        guard let focusedWindow else { return "Keyboard input refused: the app reports no focused window, so the target could not be confirmed." }
        let tolerance: CGFloat = 2
        let same = abs(focusedWindow.minX - target.minX) <= tolerance && abs(focusedWindow.minY - target.minY) <= tolerance
            && abs(focusedWindow.width - target.width) <= tolerance && abs(focusedWindow.height - target.height) <= tolerance
        return same || siblings <= 1 ? nil : "Keyboard input refused: another window of this app has focus and keys would land there. Observe again."
    }
}

enum FocusStealGuard {
    static func moved(before: pid_t?, after: pid_t?) -> Bool { before != after }
}

/// Window events use private SkyLight calls inside the pinned driver. They can break on any macOS update, so the
/// pair (macOS version, driver version) is judged here. An unlisted pair is `untested`: allowed, so it can be tested.
enum SkyLightGate {
    enum Status: Sendable, Equatable {
        case verified, untested
        case broken(String)
    }

    /// Record the final-test verdict here. 27.0.1 with 0.38.0: permissions granted, live delivery not yet confirmed.
    static let verdicts: [String: Status] = ["27.0.1|0.38.0": .untested]

    static func status(os: OperatingSystemVersion, driver: String, verdicts: [String: Status] = SkyLightGate.verdicts) -> Status {
        guard driver == CUADriverPackage.pinnedVersion else { return .broken("driver \(driver) is not the pinned \(CUADriverPackage.pinnedVersion)") }
        return verdicts["\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)|\(driver)"] ?? .untested
    }

    static var current: Status { status(os: ProcessInfo.processInfo.operatingSystemVersion, driver: CUADriverPackage.pinnedVersion) }
}
