import ApplicationServices
import Foundation

/// A command chord as a menu advertises it: `AXMenuItemCmdChar` plus the `AXMenuItemCmdModifiers` bitmask (1 shift, 2 option, 4 control; command itself is 0).
/// AppKit fires menu key equivalents only for the active app, so a background chord presses the matching menu item instead, which is what the keys would do.
struct MenuKeyEquivalent: Equatable, Sendable {
    /// Menu items searched at most, so a huge menu bar costs a bounded number of accessibility reads.
    static let maxItems = 1500
    static let maxDepth = 6

    let character: String
    let modifiers: Int

    /// Only a single character with Command held maps to a menu item; arrows, return, plain keys and other chords go out as key events.
    init?(key: String, modifiers names: [String]) {
        let held = names.compactMap { ComputerKeys.modifier($0) }
        let character = ComputerKeys.canonical(key)
        guard held.count == names.count, held.contains(where: { $0.flag == .maskCommand }), !held.contains(where: { $0.flag == .maskSecondaryFn }), character.count == 1 else { return nil }
        self.character = character.uppercased()
        modifiers = held.reduce(0) { $0 | ($1.flag == .maskShift ? 1 : $1.flag == .maskAlternate ? 2 : $1.flag == .maskControl ? 4 : 0) }
    }

    /// The `hotkey` form: the last non-modifier entry is the key and the modifiers are the others.
    init?(keys: [String]) {
        let names = keys.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let key = names.last(where: { ComputerKeys.modifier($0) == nil }) else { return nil }
        self.init(key: key, modifiers: names.filter { ComputerKeys.modifier($0) != nil })
    }

    func matches(cmdChar: String?, cmdModifiers: Int?, enabled: Bool) -> Bool {
        enabled && cmdChar?.uppercased() == character && (cmdModifiers ?? 0) == modifiers
    }

    /// The first enabled menu item with this equivalent, depth first. O(items) accessibility reads, capped at `maxItems`.
    func find(in menuBar: any ComputerElement) -> (any ComputerElement)? {
        var budget = Self.maxItems
        return find(in: menuBar, depth: 0, budget: &budget)
    }

    private func find(in element: any ComputerElement, depth: Int, budget: inout Int) -> (any ComputerElement)? {
        guard depth < Self.maxDepth else { return nil }
        for child in element.children() {
            budget -= 1
            if budget < 0 { return nil }
            let node = child.node()
            if node.role == kAXMenuItemRole as String,
               matches(cmdChar: child.text("AXMenuItemCmdChar"), cmdModifiers: child.text("AXMenuItemCmdModifiers").flatMap(Int.init), enabled: node.enabled) { return child }
            if let nested = find(in: child, depth: depth + 1, budget: &budget) { return nested }
        }
        return nil
    }
}

/// Presses the menu item a command chord stands for.
protocol MenuKeyPressing: Sendable {
    /// True when an enabled item with the equivalent was found and pressed.
    func press(_ equivalent: MenuKeyEquivalent, pid: pid_t) async -> Bool
}

struct AXMenuKeyPress: MenuKeyPressing {
    var ax: any ComputerAX = SystemComputerAX()

    func press(_ equivalent: MenuKeyEquivalent, pid: pid_t) async -> Bool {
        let ax = ax
        return await ComputerBlocking.run {
            guard let bar = ax.application(pid: pid).element(kAXMenuBarAttribute), let item = equivalent.find(in: bar) else { return false }
            return item.perform("AXPress") == .done
        }
    }
}
