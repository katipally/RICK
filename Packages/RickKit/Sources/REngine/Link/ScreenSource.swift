import RLink

/// Where the Mac's screen frames come from. The app supplies one built on ScreenCaptureKit; tests supply a fake, so no test ever captures a real screen.
public protocol ScreenSource: Sendable {
    /// Whether macOS already lets Rick record the screen. Asking never prompts: the grant is made on the Mac.
    func access() -> Bool
    /// `onEnd` is called when the capture dies on its own, not when `stop` ends it. Either way the red badge on the Mac has to be gone once `stop` has returned.
    /// `canTake` says whether some phone could use a frame right now, so a source can skip encoding one nobody takes.
    func start(_ onFrame: @escaping @Sendable (ScreenFrame) -> Void, canTake: @escaping @Sendable () -> Bool, onEnd: @escaping @Sendable () -> Void) async throws
    func stop() async
}
