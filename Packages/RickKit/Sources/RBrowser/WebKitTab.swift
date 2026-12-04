import Foundation
import RChat
import RToolsCore
import WebKit

/// A confirm or prompt a page opened and is waiting on.
struct HeldDialog {
    var kind: String
    var message: String
    var defaultText: String?
    var serial: Int
    var answer: @MainActor (_ accepted: Bool, _ text: String?) -> Void
}

/// One tab: a web view and the page events its delegates report. The session (`WebKitBrowser`) owns the tabs and decides what the events mean.
@MainActor
final class WebKitTab: NSObject {
    struct Frame {
        var slot: Int
        var key: String
        var info: WKFrameInfo
    }

    /// How long a confirm or prompt waits for the model before it is declined, so a turn that ends without answering never leaves the page frozen.
    static let heldDialogLimit = Duration.seconds(60)
    static let crashWindow = Duration.seconds(60)
    static let crashLimit = 3

    let id: Int
    let webView: WKWebView
    weak var owner: WebKitBrowser?
    var lastUsed = ContinuousClock.now
    /// Bumped by anything that can change what a snapshot would say, so a cached one is never served after it.
    private(set) var generation = 0
    var cache: (generation: Int, snapshot: PageSnapshot)?
    /// False from the start of a main-frame navigation until it finishes or fails.
    var settled = true
    var failure: NSError?
    var stopped: [String] = []
    var notes: [String] = []
    var held: HeldDialog? {
        didSet {
            guard held != nil else { return }
            let wakes = heldWaiters.values
            heldWaiters = [:]
            wakes.forEach { $0() }
        }
    }
    private var heldWaiters: [Int: @MainActor () -> Void] = [:]
    private var waiterSerial = 0
    var refusedDownload = false
    var crashed = false
    var crashes: [ContinuousClock.Instant] = []
    var lastURL: URL?
    var frames: [Frame] = []
    private var heldSerial = 0
    private var downloads: [ObjectIdentifier: WKDownload] = [:]

    /// Runs `wake` when a dialog opens, or at once when one is open. The closure it returns drops the wait.
    func whenHeld(_ wake: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        if held != nil { wake(); return {} }
        waiterSerial += 1
        let id = waiterSerial
        heldWaiters[id] = wake
        return { [weak self] in self?.heldWaiters[id] = nil }
    }

    var label: String { "t\(id)" }
    var isSettled: Bool { settled && !webView.isLoading && downloads.isEmpty }

    init(id: Int, webView: WKWebView, owner: WebKitBrowser) {
        self.id = id; self.webView = webView; self.owner = owner
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    func invalidate() { generation += 1; cache = nil }

    func takeNotes() -> [String] { defer { notes = [] }; return notes }
    func takeStopped() -> [String] { defer { stopped = [] }; return stopped }

    func frame(_ slot: Int) -> Frame? { frames.first { $0.slot == slot } }
    func drop(slot: Int) { frames.removeAll { $0.slot == slot } }

    /// Frames share a slot by address, so a frame that reloads keeps its refs' numbering. O(frames).
    func register(_ info: WKFrameInfo) {
        let key = info.request.url?.absoluteString ?? ""
        if let at = frames.firstIndex(where: { $0.key == key }) { frames[at].info = info; return }
        guard let slot = (1...WebKitBrowser.frameSlots).first(where: { slot in !frames.contains { $0.slot == slot } }) else { return }
        frames.append(Frame(slot: slot, key: key, info: info))
    }

    func answer(_ accepted: Bool, _ text: String?) {
        guard let dialog = held else { return }
        held = nil
        dialog.answer(accepted, text)
    }

    /// Ends the tab. A dialog still waiting is declined first, because WebKit requires every dialog to be answered.
    func shutdown() {
        answer(false, nil)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    private func hold(_ kind: String, _ message: String, _ defaultText: String?) async -> (accepted: Bool, text: String?) {
        heldSerial += 1
        let serial = heldSerial
        return await withCheckedContinuation { continuation in
            // A second dialog while one waits would drop the first's continuation unanswered.
            answer(false, nil)
            held = HeldDialog(kind: kind, message: message, defaultText: defaultText, serial: serial) { continuation.resume(returning: ($0, $1)) }
            Task { [weak self] in
                try? await Task.sleep(for: Self.heldDialogLimit)
                if let self, self.held?.serial == serial {
                    self.notes.append("A page dialog was closed: \(kind) \"\(Page.clip(message, 100))\"")
                    self.answer(false, nil)
                }
            }
        }
    }

    private func isCancellation(_ error: NSError) -> Bool {
        (error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) || (error.domain == "WebKitErrorDomain" && error.code == 102)
    }

    private func fail(_ error: any Error) {
        let error = error as NSError
        if !isCancellation(error) { failure = error }
        settled = true
    }
}

extension WebKitTab: WKNavigationDelegate {
    private static let allowedSchemes: Set<String> = ["http", "https", "about", "blob"]

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        #if os(iOS)
        preferences.preferredContentMode = owner?.options.desktopMode == true ? .desktop : .mobile
        #endif
        guard action.targetFrame?.isMainFrame ?? true, let url = action.request.url else { return (.allow, preferences) }
        let scheme = url.scheme?.lowercased() ?? ""
        guard Self.allowedSchemes.contains(scheme) else {
            notes.append("A link to a \(scheme): address was not opened.")
            settled = true
            return (.cancel, preferences)
        }
        if let host = url.host(percentEncoded: false)?.lowercased(), let reason = await owner?.judge?(host) {
            stopped.append("A page navigation was stopped. " + reason)
            settled = true
            return (.cancel, preferences)
        }
        if action.shouldPerformDownload {
            guard owner?.options.downloads != nil else { refusedDownload = true; settled = true; return (.cancel, preferences) }
            return (.download, preferences)
        }
        return (.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let attachment = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true
        guard response.isForMainFrame, attachment || !response.canShowMIMEType else { return .allow }
        guard owner?.options.downloads != nil else { refusedDownload = true; settled = true; return .cancel }
        return .download
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) { settled = false }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        lastURL = webView.url
        invalidate()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        settled = true
        invalidate()
        owner?.pageFinished()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: any Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: any Error) { fail(error) }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { owner?.processDied(self) }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { track(download) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { track(download) }

    private func track(_ download: WKDownload) {
        download.delegate = self
        downloads[ObjectIdentifier(download)] = download
    }
}

extension WebKitTab: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let destination = owner?.downloadDestination(for: suggestedFilename) else { downloads[ObjectIdentifier(download)] = nil; return nil }
        notes.append("Downloading \(destination.lastPathComponent) to Rick's downloads folder.")
        return destination
    }

    func downloadDidFinish(_ download: WKDownload) {
        downloads[ObjectIdentifier(download)] = nil
        notes.append("A download finished.")
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        downloads[ObjectIdentifier(download)] = nil
        notes.append("A download failed: \(error.localizedDescription)")
    }
}

extension WebKitTab: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        owner?.popup(configuration: configuration)
    }

    func webViewDidClose(_ webView: WKWebView) { owner?.pageClosed(self) }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        notes.append("A page dialog was closed: alert \"\(Page.clip(message, 100))\"")
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await hold("confirm", message, nil).accepted
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        let answer = await hold("prompt", prompt, defaultText)
        return answer.accepted ? answer.text ?? defaultText ?? "" : nil
    }
}
