import ApplicationServices
import Foundation

/// Finds the menu an app has open outside its menu bar, which takes keys for its menu.
protocol OpenMenuFinding: Sendable {
    /// The menu the app has open outside its menu bar, such as a context menu; nil when there is none or it cannot be read.
    func openMenu(pid: pid_t) async -> (any ComputerElement)?
}

extension OpenMenuFinding {
    func openMenu(pid: pid_t) async -> (any ComputerElement)? { nil }
}

struct AXOpenMenu: OpenMenuFinding {
    /// Menu items searched at most, so a huge menu bar costs a bounded number of accessibility reads.
    static let maxItems = 1500

    var ax: any ComputerAX = SystemComputerAX()

    /// An `AXMenu` under the application element other than through its menu bar, whose menus are always in the tree. Looks two levels down, since a context menu hangs off the app or one of its windows.
    /// O(children), capped at `maxItems` reads.
    func openMenu(pid: pid_t) async -> (any ComputerElement)? {
        let ax = ax
        return await ComputerBlocking.run {
            var budget = Self.maxItems
            for child in ax.application(pid: pid).children() where child.node().role != kAXMenuBarRole as String {
                if child.node().role == kAXMenuRole as String { return child }
                for grandchild in child.children() {
                    budget -= 1
                    if budget < 0 { return nil }
                    if grandchild.node().role == kAXMenuRole as String { return grandchild }
                }
            }
            return nil
        }
    }
}
