import CoreGraphics
import Foundation
import RChat

/// What an input or browser call is aimed at, resolved by the read side before a hook runs. A stale token or capture never reaches a hook.
struct ComputerInputTarget: Sendable {
    let pid: pid_t
    let windowID: Int?
    /// Set when the call carried an `element_token`: the live element, its screen frame and its snapshot.
    let resolved: ResolvedElement?
    /// Set when the call carried a `capture_id` this driver issued: the pixel frame `x` and `y` are in.
    let capture: ComputerCapture?

    var element: (any ComputerElement)? { resolved?.element }
}

struct ComputerInputRequest: Sendable {
    let tool: String
    let arguments: ComputerArguments
    let session: String
    /// Nil for calls with no window, such as `move_cursor`.
    let target: ComputerInputTarget?
}

/// The routes that need synthetic events: pixel clicks, keys, scrolling, dragging and the pointer. Each returns the reply the driver's
/// tool of the same name returns (`ComputerReply.action` on success, `ComputerReply.refusal` when nothing was sent). A route a type does not
/// implement keeps its default, which refuses with `background_unavailable`; so an implementation supplies only the routes it has.
///
/// Register an implementation by passing it to `RickComputerDriver(input:)`.
protocol RickComputerInput: Sendable {
    /// `click` with no `element_token`: `x` and `y` are pixels of the screenshot named by `capture_id`.
    func click(_ request: ComputerInputRequest) async throws -> JSONValue
    /// `type_text` when the accessibility route does not apply: a pixel target, web content, or a terminal. Types `text` one character at a time.
    func typeText(_ request: ComputerInputRequest) async throws -> JSONValue
    func pressKey(_ request: ComputerInputRequest) async throws -> JSONValue
    func hotkey(_ request: ComputerInputRequest) async throws -> JSONValue
    func scroll(_ request: ComputerInputRequest) async throws -> JSONValue
    func drag(_ request: ComputerInputRequest) async throws -> JSONValue
    func moveCursor(_ request: ComputerInputRequest) async throws -> JSONValue
    /// An act finished on the background route, so Rick no longer holds the real pointer and keyboard: the takeover watch, which guards only those, is let go.
    func backgroundActDone() async
    /// Rick's cursor travels to an element an accessibility act is about to press, so an act that posts no pointer event is still shown.
    func showAction(at point: CGPoint, width: CGFloat, window: Int?) async
    /// The session ended: anything held for its length, such as the takeover watch, is let go.
    func finish() async
}

/// Page-level browser access: DOM state, preparation of a browser, DOM clicks and navigation. Same contract as `RickComputerInput`,
/// replies in the shape of `get_browser_state`, `browser_prepare`, `browser_click` and `browser_navigate`; the default refuses with `browser_unavailable`.
///
/// Register an implementation by passing it to `RickComputerDriver(dom:)`.
protocol RickWindowDOM: Sendable {
    func browserState(_ request: ComputerInputRequest) async throws -> JSONValue
    func browserPrepare(_ request: ComputerInputRequest) async throws -> JSONValue
    func browserClick(_ request: ComputerInputRequest) async throws -> JSONValue
    func browserNavigate(_ request: ComputerInputRequest) async throws -> JSONValue
    func page(_ request: ComputerInputRequest) async throws -> JSONValue
}

extension RickComputerInput {
    func click(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func typeText(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func pressKey(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func hotkey(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func scroll(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func drag(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func moveCursor(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func backgroundActDone() async {}
    func showAction(at point: CGPoint, width: CGFloat, window: Int?) async {}
    func finish() async {}

    private static func unavailable(_ request: ComputerInputRequest) -> JSONValue {
        ComputerReply.refusal("background_unavailable", "Rick's computer driver has no background route for \(request.tool) yet, so nothing was sent.")
    }
}

extension RickWindowDOM {
    func browserState(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func browserPrepare(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func browserClick(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func browserNavigate(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }
    func page(_ request: ComputerInputRequest) async throws -> JSONValue { Self.unavailable(request) }

    private static func unavailable(_ request: ComputerInputRequest) -> JSONValue {
        ComputerReply.refusal("browser_unavailable", "Rick's computer driver has no browser route for \(request.tool) yet, so nothing was sent.")
    }
}

struct UnavailableComputerInput: RickComputerInput {}
struct UnavailableWindowDOM: RickWindowDOM {}
