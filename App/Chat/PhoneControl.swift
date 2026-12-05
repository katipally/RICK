import CoreGraphics
import Foundation
import Observation
import RBrowser
import RChat
import RComputer
import RCore
import RHome
import RLink

/// Who drives this Mac while an iPhone views it: nobody, a task, one phone, or the person at the Mac. A phone takes control only from an open "View screen"; it pauses the tasks that drive the screen
/// (`TaskControl` hold, reason `person`), and gives them back when it lets go, which makes each read the screen again. The person's own keyboard or mouse ends it for the phone at once and leaves the tasks held.
/// Rick's own browser is taken over instead (`BrowserPreviewing`): its window is Rick's, which the driver refuses, so taps, scrolls and typing reach the page as page events, and letting go makes Rick read the page again.
@MainActor
final class PhoneControl {
    private static let idleLimit = Duration.seconds(300)
    private static let settle = Duration.seconds(5)
    /// Finger travel in points that makes one wheel notch.
    private static let notch = 40.0
    /// A press and release closer than this in points is a click.
    private static let slop = 4.0

    private let send: (LinkControl, String) async throws -> Void
    private let frame: (String, ViewTarget) async -> CGRect?
    private let target: () async -> TaskControl.Target?
    private let browser: () -> (any BrowserPreviewing)?
    private let tasks: () -> [TaskID]
    private let peers: () -> Set<String>
    private let driving: (Bool) -> Void

    private var viewing: [String: ViewTarget] = [:]
    private var sent: [String: ControlState] = [:]
    private var holder: String?
    /// Goes up on every take and release, so input queued under one hold never runs under the next.
    private var generation = 0
    private var taking: String?
    private var local = false
    private var paused: Set<TaskID> = []
    private var lastInput = ContinuousClock.now
    private var idleWatch: Task<Void, Never>?
    private var queue: Task<Void, Never>?
    private var drag: (from: CGPoint, modifiers: [String])?
    private var carry = CGSize.zero
    /// The newest pointer move not yet sent. Older ones are dropped, so hover never lags behind the finger.
    private var hover: PointerInput?
    private var stopped = false

    init(send: @escaping (LinkControl, String) async throws -> Void, frame: @escaping (String, ViewTarget) async -> CGRect?, target: @escaping () async -> TaskControl.Target?,
         browser: @escaping () -> (any BrowserPreviewing)?, tasks: @escaping () -> [TaskID], peers: @escaping () -> Set<String>, driving: @escaping (Bool) -> Void) {
        (self.send, self.frame, self.target, self.browser, self.tasks, self.peers, self.driving) = (send, frame, target, browser, tasks, peers, driving)
        watchPeers()
    }

    /// A control message from the phone `device`; a kind that is not about viewing or control is ignored.
    func handle(_ control: LinkControl, from device: String) {
        switch control.kind {
        case ViewKind.start:
            guard let start = try? control.decode(ViewStart.self) else { return }
            viewing[device] = start.target
            sent[device] = nil
            push(state(for: device), to: device)
        case ViewKind.stop: forget(device)
        case InputKind.controlRequest:
            guard let request = try? control.decode(ControlRequest.self) else { return }
            if request.take { Task { await take(device) } } else { release(device) }
        case InputKind.pointer: if let input = try? control.decode(PointerInput.self) { pointer(input, from: device) }
        case InputKind.key: if let input = try? control.decode(KeyInput.self) { key(input, from: device) }
        default: break
        }
    }

    /// A task or chat turn started, ended or looked at a window, which changes whether the agent is driving. One that begins while a phone holds or takes control is held too.
    func refresh() {
        if taking != nil || holder.map({ viewing[$0] != .browser }) == true { holdTasks() }
        changed()
    }

    /// The person on the Mac takes it back from the phone, or cancels a take still waiting for the driver to go quiet.
    func takeBack() {
        taking = nil
        local = false
        relinquish()
        changed()
    }

    /// `device`'s viewing ended on its own (lease, no task, failed send), so it holds nothing.
    func viewingEnded(_ device: String) { forget(device) }

    func stop() {
        stopped = true
        taking = nil
        relinquish()
        viewing = [:]
        sent = [:]
        local = false
    }

    // MARK: control

    private func take(_ device: String) async {
        guard let shown = viewing[device], holder != device, taking == nil else { return }
        if shown == .browser { return takeBrowser(device) }
        guard await frame(device, shown) != nil else { return push(ControlState(driver: state(for: device).driver, reason: String(localized: "The window Rick was using is gone")), to: device) }
        DisplayWake.shared.wake()
        guard holder == nil, taking == nil else { return push(state(for: device), to: device) }
        taking = device
        changed()
        holdTasks()
        let deadline = ContinuousClock.now + Self.settle
        while await DriverHost.shared.isBusy, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        let wanted = taking == device && viewing[device] != nil && peers().contains(device)
        taking = nil
        guard wanted else {
            releaseHolds()
            return changed()
        }
        let issued = generation + 1
        guard RemoteHand.watchHand({ [weak self] in Task { @MainActor in self?.handSeen(issued) } }) else {
            RemoteHand.stopWatchingHand()
            releaseHolds()
            changed()
            return push(ControlState(driver: state(for: device).driver, reason: String(localized: "Allow Input Monitoring on the Mac so the person there can take back control")), to: device)
        }
        hold(for: device)
    }

    private func takeBrowser(_ device: String) {
        guard holder == nil else { return push(state(for: device), to: device) }
        guard let browser = browser(), browser.activity != nil else {
            return push(ControlState(driver: state(for: device).driver, reason: String(localized: "Nothing is open in Rick's browser")), to: device)
        }
        browser.takeOver()
        hold(for: device)
        watchBrowser(generation)
    }

    /// Ends the phone's hold once the page goes back to Rick from the Mac (Give back, or its window closed), so the phone shows Rick in control again.
    private func watchBrowser(_ issued: Int) {
        guard generation == issued, let browser = browser() else { return }
        withObservationTracking { _ = browser.activity?.holder } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == issued else { return }
                if self.browser()?.activity?.holder == .person { self.watchBrowser(issued) } else { self.relinquish() }
            }
        }
    }

    private func hold(for device: String) {
        holder = device
        generation += 1
        local = false
        lastInput = .now
        idleWatch = Task { [weak self] in
            while !Task.isCancelled, let self, self.holder != nil {
                let due = self.lastInput + Self.idleLimit
                if ContinuousClock.now >= due { return self.relinquish() }
                try? await Task.sleep(until: due, clock: .continuous)
            }
        }
        changed()
    }

    /// The phone lets go, its viewing ended, or it left, or it was idle too long. The tasks it held go on and read the screen again.
    private func relinquish(handedToPerson: Bool = false) {
        guard let held = holder else { return }
        if viewing[held] == .browser { browser()?.giveBack() }
        holder = nil
        generation += 1
        idleWatch?.cancel()
        RemoteHand.stopWatchingHand()
        RemoteHand.end()
        drag = nil
        carry = .zero
        hover = nil
        queue?.cancel()
        queue = nil
        if handedToPerson {
            local = true
            paused = []
        } else {
            releaseHolds()
        }
        changed()
    }

    private func holdTasks() {
        for id in tasks() where TaskControl.shared.hold(for: id) == nil && TaskControl.shared.pause(id, .person) { paused.insert(id) }
    }

    private func releaseHolds() {
        for id in paused where TaskControl.shared.hold(for: id)?.reason == .person { TaskControl.shared.release(id) }
        paused = []
    }

    /// The person touched the Mac's input once, ending the watch (`Takeover`). A hand seen after the hold it watched ended is ignored.
    private func handSeen(_ issued: Int) {
        guard generation == issued else { return }
        relinquish(handedToPerson: true)
    }

    private func release(_ device: String) {
        if taking == device { taking = nil }
        if holder == device { relinquish() }
    }

    private func forget(_ device: String) {
        release(device)
        viewing[device] = nil
        sent[device] = nil
        if viewing.isEmpty { local = false }
    }

    /// Phones that drop off the link stop viewing and lose control. Re-armed on each change until `stop`.
    private func watchPeers() {
        guard !stopped else { return }
        withObservationTracking { _ = peers() } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let alive = self.peers()
                for device in self.viewing.keys where !alive.contains(device) { self.forget(device) }
                self.watchPeers()
            }
        }
    }

    // MARK: state

    private func state(for device: String) -> ControlState {
        if let holder { return ControlState(driver: .phone, reason: holder == device ? nil : String(localized: "Another iPhone has control")) }
        if local { return ControlState(driver: .local, reason: String(localized: "Someone is using the Mac")) }
        return ControlState(driver: tasks().isEmpty ? .idle : .agent)
    }

    private func changed() {
        driving(holder != nil || taking != nil)
        for device in viewing.keys where sent[device] != state(for: device) { push(state(for: device), to: device) }
    }

    private func push(_ state: ControlState, to device: String) {
        sent[device] = state
        guard let message = try? LinkControl(kind: InputKind.controlState, state) else { return }
        Task { [send] in try? await send(message, device) }
    }

    // MARK: input

    private func accepts(_ device: String) -> Bool {
        guard holder == device else { return false }
        lastInput = .now
        return true
    }

    /// The point of `input` in global points, from the streamed content as it is now, clamped inside it.
    private func mapped(_ input: PointerInput, for device: String) async -> CGPoint? {
        guard let shown = viewing[device], let rect = await frame(device, shown), !rect.isEmpty else { return nil }
        let (u, v) = (min(max(input.x, 0), 1.0.nextDown), min(max(input.y, 0), 1.0.nextDown))
        return CGPoint(x: rect.minX + u * rect.width, y: rect.minY + v * rect.height)
    }

    private func pointer(_ input: PointerInput, from device: String) {
        guard accepts(device) else { return }
        if viewing[device] == .browser {
            let event: BrowserInput? = switch input.action {
            case .click, .doubleClick: .tap(x: input.x, y: input.y)
            case .scroll: .scroll(dx: input.dx, dy: input.dy)
            case .move, .down, .up, .rightClick: nil
            }
            return browse(event, from: device)
        }
        guard input.action != .move else { return move(input, from: device) }
        DisplayWake.shared.wake()
        let modifiers = input.modifiers.map(\.driverName)
        let wheel = input.action == .scroll ? wheelStep(input) : nil
        guard input.action != .scroll || wheel != nil else { return }
        act(for: device) { [self] target in
            guard let point = await mapped(input, for: device) else { return relinquish() }
            switch input.action {
            case .move: break
            case .down: drag = (point, modifiers)
            case .up:
                guard let start = drag else { return }
                drag = nil
                if hypot(point.x - start.from.x, point.y - start.from.y) < Self.slop {
                    try await RemoteHand.click(at: start.from, button: "left", count: 1, modifiers: start.modifiers, in: target)
                } else {
                    try await RemoteHand.drag(from: start.from, to: point, modifiers: start.modifiers, in: target)
                }
            case .click, .doubleClick, .rightClick:
                try await RemoteHand.click(at: point, button: input.action == .rightClick ? "right" : "left", count: input.action == .doubleClick ? 2 : 1, modifiers: modifiers, in: target)
            case .scroll:
                if let wheel { try await RemoteHand.scroll(at: point, direction: wheel.direction, amount: wheel.amount, in: target) }
            }
        }
    }

    /// Keeps `input` as the pointer's next stop and queues one move to it unless one is already queued, which then takes this newer point instead. Only a display's pointer is real.
    private func move(_ input: PointerInput, from device: String) {
        guard viewing[device] == .display else { return }
        let queued = hover != nil
        hover = input
        guard !queued else { return }
        act(for: device, isHover: true) { [self] target in
            guard let input = hover else { return }
            hover = nil
            guard let point = await mapped(input, for: device) else { return }
            try await RemoteHand.hover(at: point, in: target)
        }
    }

    /// Adds `input`'s travel to what is left over and takes out whole notches, so a flood of small scrolls queues one driver call per notch and not one per message.
    private func wheelStep(_ input: PointerInput) -> (direction: String, amount: Int)? {
        carry.width += input.dx
        carry.height += input.dy
        let vertical = abs(carry.height) >= abs(carry.width)
        let steps = Int((vertical ? carry.height : carry.width) / Self.notch)
        guard steps != 0 else { return nil }
        if vertical { carry.height -= Double(steps) * Self.notch } else { carry.width -= Double(steps) * Self.notch }
        return (vertical ? (steps > 0 ? "down" : "up") : (steps > 0 ? "right" : "left"), abs(steps))
    }

    private func key(_ input: KeyInput, from device: String) {
        guard accepts(device) else { return }
        if viewing[device] == .browser { return browse(input.key.map { .key($0.domName) } ?? input.text.map { .text($0) }, from: device) }
        DisplayWake.shared.wake()
        let modifiers = input.modifiers.map(\.driverName)
        act(for: device) { target in
            if let key = input.key {
                try await RemoteHand.press(key.driverName, modifiers: modifiers, in: target)
            } else if let text = input.text, !modifiers.isEmpty, text.count == 1 {
                try await RemoteHand.hotkey(modifiers + [text.lowercased()], in: target)
            } else if let text = input.text {
                try await RemoteHand.type(text, in: target)
            }
        }
    }

    /// Queues `input` for the page after everything before it, under the hold it came in.
    private func browse(_ input: BrowserInput?, from device: String) {
        guard let input else { return }
        let previous = queue, issued = generation
        queue = Task { [self] in
            await previous?.value
            guard holder == device, generation == issued, !Task.isCancelled else { return }
            await browser()?.deliver(input)
        }
    }

    /// Runs `work` after everything before it, on the device's current target. A refusal goes to the phone as the reason, except that a hover over Rick's own window or off the target is dropped silently, since moves arrive about once per frame.
    /// A hover job that cannot reach `work` still empties the `hover` slot, so the next move queues a job again.
    private func act(for device: String, isHover: Bool = false, _ work: @escaping @MainActor (RemoteHand.Target) async throws -> Void) {
        let previous = queue, issued = generation
        queue = Task { [self] in
            await previous?.value
            guard holder == device, generation == issued, !Task.isCancelled else { return }
            let remote: RemoteHand.Target? = switch viewing[device] {
            case .display: .display
            case .task: await target().map { .window($0) }
            case .browser, nil: nil
            }
            do {
                guard let remote else {
                    if isHover { hover = nil }
                    throw RemoteHand.Refusal.gone
                }
                try await work(remote)
            } catch let refusal as RemoteHand.Refusal {
                if isHover, refusal == .own || refusal == .outside { return }
                push(ControlState(driver: .phone, reason: refusal.reason), to: device)
            } catch where !(error is CancellationError) {
                RickLog.error("A control action from the phone failed: \(RickLog.kind(error), privacy: .public)")
            } catch {}
        }
    }
}

private extension KeyModifier {
    var driverName: String {
        switch self {
        case .command: "cmd"
        case .option: "option"
        case .control: "ctrl"
        case .shift: "shift"
        }
    }
}

private extension SpecialKey {
    /// The DOM `KeyboardEvent.key` value, for Rick's browser.
    var domName: String {
        switch self {
        case .returnKey: "Enter"
        case .escape: "Escape"
        case .tab: "Tab"
        case .delete: "Backspace"
        case .forwardDelete: "Delete"
        case .left: "ArrowLeft"
        case .right: "ArrowRight"
        case .up: "ArrowUp"
        case .down: "ArrowDown"
        case .home: "Home"
        case .end: "End"
        case .pageUp: "PageUp"
        case .pageDown: "PageDown"
        case .space: " "
        }
    }

    var driverName: String {
        switch self {
        case .returnKey: "return"
        case .escape: "escape"
        case .tab: "tab"
        case .delete: "delete"
        case .forwardDelete: "forward_delete"
        case .left: "left"
        case .right: "right"
        case .up: "up"
        case .down: "down"
        case .home: "home"
        case .end: "end"
        case .pageUp: "pageup"
        case .pageDown: "pagedown"
        case .space: "space"
        }
    }
}
