import AppKit
import AuthenticationServices
import RChat
import RMCP

/// MCP sign-in in the system web sheet. The sheet ends on `rick://oauth/callback` and hands that URL straight back.
@MainActor
enum MCPWebAuth {
    private static let presenter = Presenter()
    private static var active: ASWebAuthenticationSession?

    static func session() -> MCPBrowserSession {
        MCPBrowserSession(redirectURI: "rick://oauth/callback", authorize: { url in try await authenticate(url) }, end: { Task { @MainActor in active?.cancel(); active = nil } })
    }

    private static func authenticate(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme("rick")) { callback, error in
                Task { @MainActor in active = nil }
                if let callback { continuation.resume(returning: callback) }
                else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { continuation.resume(throwing: MCPSignInNeeded("Sign-in was cancelled.", refusedByPerson: true)) }
                else { continuation.resume(throwing: error ?? CancellationError()) }
            }
            session.presentationContextProvider = presenter
            active = session
            if !session.start() { continuation.resume(throwing: ChatError.invalidRequest("Rick could not open the sign-in page.")) }
        }
    }

    private final class Presenter: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { NSApp.keyWindow ?? NSApp.windows.first(where: \.canBecomeMain) ?? ASPresentationAnchor() }
    }
}
