import CoreGraphics
import Foundation

/// Who has the page: Rick, or the person who took it over.
public enum BrowserHolder: Sendable, Equatable { case rick, person }

/// What a browser card or a remote viewer shows about Rick's browser.
public struct BrowserActivity: Sendable, Equatable {
    public var title: String
    public var url: URL?
    public var holder: BrowserHolder
    /// Rick acted on the page or a page loaded in the last few seconds, so a picture of it may have changed.
    public var busy: Bool
    public var tabs: Int

    public init(title: String, url: URL?, holder: BrowserHolder, busy: Bool, tabs: Int) {
        (self.title, self.url, self.holder, self.busy, self.tabs) = (title, url, holder, busy, tabs)
    }
}

/// The person's input from a picture of the page, as page events. `x` and `y` are 0...1 across the visible page from its top left; `key` is a DOM key name such as "Enter" or "Backspace".
public enum BrowserInput: Sendable, Equatable { case tap(x: Double, y: Double), scroll(dx: Double, dy: Double), text(String), key(String) }

/// Rick's browser as something to watch from elsewhere: the chat's browser card and the iPhone's view of the Mac's browser. Pictures come from the web view itself, so no screen capture is involved.
@MainActor public protocol BrowserPreviewing: AnyObject {
    /// Nil when nothing is open. Its holder and tab count are observable; the title and `busy` are read fresh on each access.
    var activity: BrowserActivity? { get }
    /// The visible page, at most `maxDimension` pixels on its longer side, or nil when nothing is open or it could not be drawn.
    func preview(maxDimension: Int) async -> CGImage?
    /// Reaches the page only while the person holds it.
    func deliver(_ input: BrowserInput) async
    func takeOver()
    /// The person may have changed anything, so Rick's next acting step fails until it reads the page again.
    func giveBack()
}
