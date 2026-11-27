import ApplicationServices
import CoreGraphics
import Foundation
import RChat
import ScreenCaptureKit

/// FNV-1a over 64 bits: the same bytes give the same value in every process, so a signature can be compared across polls and asserted in tests.
struct Fingerprint {
    private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325

    mutating func add(_ byte: UInt8) { value = (value ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
    mutating func add(_ text: String) { text.utf8.forEach { add($0) }; add(0xff) }
    mutating func add(_ number: Int) { withUnsafeBytes(of: number.littleEndian) { $0.forEach { add($0) } } }
}

/// Whether an act changed its window, told from the window itself and never from the driver, whose reads would replace the element tokens the model holds.
/// An accessibility signature is polled until two reads agree; when the tree did not change, or the act was a pixel act, a 32 x 32 luminance glance of the window decides. The glance is hashed and discarded.
@MainActor
final class ActSettle {
    struct Target: Sendable {
        var pid: pid_t
        var window: Int?
        /// Whether a glance may be taken: the window is known and its app is not a sensitive one.
        var glances: Bool
        /// An act aimed at a point, which the tree cannot vouch for.
        var pixelAct: Bool
    }

    struct Sources: Sendable {
        var tree: @Sendable (pid_t, Int?) async -> UInt64?
        var pixels: @Sendable (Int) async -> UInt64?

        static let system = Sources(tree: { await WindowSignature.signature(pid: $0, window: $1) }, pixels: { await WindowSignature.glance(window: $0) })
    }

    struct Timing: Sendable {
        var interval = Duration.milliseconds(150)
        var limit = Duration.seconds(2)
        /// How long a reading taken after the last act still stands for the window's state before the next one.
        var fresh = Duration.milliseconds(1500)
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
        var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    }

    private struct Key: Hashable {
        let pid: pid_t
        let window: Int?
    }

    private struct Seen {
        var tree: UInt64?
        var pixels: UInt64?
        var at: ContinuousClock.Instant
    }

    private static let remembered = 32

    private let sources: Sources
    private let timing: Timing
    private var seen: [Key: Seen] = [:]

    init(sources: Sources = .system, timing: Timing = Timing()) { self.sources = sources; self.timing = timing }

    /// Takes the reading an act is judged against, unless one from the window's last settle still stands. The tree and the glance are read together.
    func prepare(_ target: Target) async {
        let key = Key(pid: target.pid, window: target.window)
        let held = seen[key].flatMap { timing.now() - $0.at < timing.fresh ? $0 : nil }
        let window = target.glances ? target.window : nil
        if held?.tree != nil, held?.pixels != nil || window == nil { return }
        async let tree = held?.tree == nil ? sources.tree(target.pid, target.window) : held?.tree
        async let pixels = held?.pixels == nil ? glance(window) : held?.pixels
        store(Seen(tree: await tree, pixels: await pixels, at: timing.now()), for: key)
    }

    /// An act that is not polled, such as a raised window or a menu choice, changes what the held reading stood for.
    func forget(pid: pid_t) { seen = seen.filter { $0.key.pid != pid } }

    /// Polls the window every `interval` until two reads agree or `limit` passes, then says whether it changed. Nil when there is nothing to say: no reading before the act, the tree
    /// unreadable, or a pixel act with no glance to compare. O(polls x nodes), at most `limit / interval` polls of `WindowSignature.maxNodes` nodes each.
    func settle(_ target: Target) async -> String? {
        let key = Key(pid: target.pid, window: target.window)
        guard let before = seen[key], let origin = before.tree else { return nil }
        let began = timing.now()
        guard var last = await sources.tree(target.pid, target.window) else { return nil }
        var stable = false
        while !stable, timing.now() - began < timing.limit {
            guard (try? await timing.pause(timing.interval)) != nil, let next = await sources.tree(target.pid, target.window) else { return nil }
            stable = next == last
            last = next
        }
        let treeChanged = last != origin
        let after = stable && !treeChanged && target.glances ? await glance(target.window) : nil
        let milliseconds = Int((timing.now() - began) / .milliseconds(1))
        guard stable else {
            seen[key] = nil
            return "Still changing after \(milliseconds) ms; the window had not settled. Read it again before the next step."
        }
        store(Seen(tree: last, pixels: after ?? (treeChanged ? nil : before.pixels), at: timing.now()), for: key)
        let pixelsChanged = after.flatMap { now in before.pixels.map { $0 != now } }
        if treeChanged || pixelsChanged == true { return "Settled after \(milliseconds) ms; the window changed." }
        if target.pixelAct, pixelsChanged == nil { return nil }
        return "Settled after \(milliseconds) ms; nothing in the window changed, the act may have missed."
    }

    /// A glance of `window`, or nil for no window.
    func glance(_ window: Int?) async -> UInt64? {
        guard let window else { return nil }
        return await sources.pixels(window)
    }

    private func store(_ reading: Seen, for key: Key) {
        if seen.count >= Self.remembered, seen[key] == nil { seen = [:] }
        seen[key] = reading
    }
}

/// What a window shows as two cheap hashes: its accessibility signature and a pixel glance.
enum WindowSignature {
    static let maxNodes = 1500
    static let side = 32
    private static let valued: Set<String> = [kAXCheckBoxRole, kAXRadioButtonRole, kAXSliderRole, kAXPopUpButtonRole, kAXDisclosureTriangleRole, kAXScrollBarRole, "AXSwitch"]
    private static let typed: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

    /// The signature of `pid`'s window, or of every window when none is named. Nil without Accessibility access, or when the app did not answer in time. Off the main actor.
    static func signature(pid: pid_t, window: Int?) async -> UInt64? {
        guard ComputerPermissions.current.accessibility else { return nil }
        let bounds = window.flatMap { WindowCatalog.window(id: $0)?.bounds }
        let root = SystemComputerBackend().root(pid: pid)
        return (try? await bounded(0.9) { signature(of: root, window: bounds, budget: WalkBudget(seconds: 0.7, maxNodes: maxNodes)) }) ?? nil
    }

    /// A hash of what a person would notice change in the window `bounds` marks (every window when nil): each control's role, label with digit runs masked as "#", frame to the nearest 8 points,
    /// and whether it is enabled and focused, plus the value of a toggle or a text field. A secure field counts by its role alone. Another window of the app counts as one control, so a dialog opening shows.
    /// The menu bar is left out. Nil when the walk ran out of time, since a cut-short walk cannot be compared; running out of nodes is the same cut every time and still counts. O(nodes), at most `budget`.
    static func signature(of root: any UIElementRef, window bounds: CGRect?, budget: WalkBudget) -> UInt64? {
        var budget = budget
        var hash = Fingerprint()
        let tops = root.children().compactMap { child -> (element: any UIElementRef, node: UINode)? in
            let node = child.node()
            return node.role == kAXMenuBarRole ? nil : (child, node)
        }
        let matching = tops.map { top in bounds.flatMap { bounds in top.node.frame.map { near($0, bounds) } } ?? false }
        let everything = !matching.contains(true)
        var stack = tops.enumerated().reversed().map { (element: $0.element.element, node: Optional($0.element.node), deep: everything || matching[$0.offset]) }
        while let (element, known, deep) = stack.popLast() {
            guard budget.spend() else { return budget.visited >= budget.maxNodes ? hash.value : nil }
            let node = known ?? element.node()
            mix(node, into: &hash)
            guard deep, !node.isSecure else { continue }
            stack.append(contentsOf: element.children().reversed().map { (element: $0, node: nil, deep: true) })
        }
        return hash.value
    }

    private static func near(_ frame: CGRect, _ bounds: CGRect) -> Bool {
        abs(frame.minX - bounds.minX) <= 4 && abs(frame.minY - bounds.minY) <= 4 && abs(frame.width - bounds.width) <= 4 && abs(frame.height - bounds.height) <= 4
    }

    private static func mix(_ node: UINode, into hash: inout Fingerprint) {
        hash.add(node.role)
        guard !node.isSecure else { return }
        hash.add(masked(node.label))
        if let frame = node.frame { for part in [frame.minX, frame.minY, frame.width, frame.height] { hash.add(Int((part / 8).rounded())) } }
        hash.add(node.enabled ? 1 : 0)
        hash.add(node.focused ? 1 : 0)
        if valued.contains(node.role) { hash.add(String(node.value.prefix(40))) }
        else if typed.contains(node.role) { hash.add(String(node.value.prefix(256))); hash.add(node.value.count) }
    }

    /// `text` with each run of digits as one "#", so a clock, a counter or a progress figure is not a change.
    static func masked(_ text: String) -> String {
        var result = "", inDigits = false
        for character in text {
            if character.isASCII, character.isNumber {
                if !inDigits { result.append("#") }
                inDigits = true
            } else {
                result.append(character)
                inDigits = false
            }
        }
        return result
    }

    /// The window as 32 x 32 luminance, hashed. Nil without Screen Recording access, for a window not on screen, or when ScreenCaptureKit does not answer in time.
    static func glance(window id: Int) async -> UInt64? {
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await ScreenshotTimeout.content(excludingDesktopWindows: true, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { Int($0.windowID) == id }),
              let image = try? await ScreenshotTimeout.captureImage(SCContentFilter(desktopIndependentWindow: window), .still(width: side, height: side, windowOnly: true), limit: .seconds(1.5)) else { return nil }
        return luminanceHash(of: image)
    }

    /// `image` redrawn as `side` x `side` gray pixels and hashed with each level cut to 16, so the noise of a scaled capture is not a change. O(side^2).
    static func luminanceHash(of image: CGImage) -> UInt64? {
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        var hash = Fingerprint()
        pixels.forEach { hash.add($0 >> 4) }
        return hash.value
    }
}
