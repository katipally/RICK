import RLink

/// Where the Mac's screen frames come from. The app supplies one built on ScreenCaptureKit; tests supply a fake, so no test ever captures a real screen.
public protocol ScreenSource: Sendable {
    /// Whether macOS already lets Rick record the screen. Asking never prompts: the grant is made on the Mac.
    func access() -> Bool
    func start(_ onFrame: @escaping @Sendable (ScreenFrame) -> Void) async throws
    func stop() async
}
