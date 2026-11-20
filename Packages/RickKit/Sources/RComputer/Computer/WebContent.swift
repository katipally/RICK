import ApplicationServices
import Foundation

/// Tells whether an element is page content, which keeps its own copy of what its fields hold.
enum WebContent {
    private static let depth = 24

    /// Whether the element sits under a web area, within `depth` parents.
    static func isWeb(_ element: any ComputerElement) -> Bool {
        var current: (any ComputerElement)? = element
        for _ in 0..<depth {
            guard let here = current else { return false }
            if here.node().role == "AXWebArea" { return true }
            current = here.element(kAXParentAttribute)
        }
        return false
    }

    /// Whether text written to `element` goes through a page, which keeps its own copy of what a field holds: the element sits under a web area, or the app is Chromium
    /// or Electron, whose pages Accessibility only mirrors.
    static func isWebContent(_ element: any ComputerElement, pid: pid_t) -> Bool { SystemComputerBackend.isChromium(pid: pid) || isWeb(element) }
}
