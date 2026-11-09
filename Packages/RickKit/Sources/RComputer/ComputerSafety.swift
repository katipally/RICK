import Foundation
import RChat

enum ComputerSafety {
    /// Word stems, folded for case and accents, in the languages Mac UIs ship most. A stem matches the start
    /// of any word, so "Deleting…" and "Supprimer" both ask.
    private static let stems: Set<String> = [
        "delet", "remov", "send", "pay", "buy", "purchas", "submit", "quit", "eras", "trash",
        "supprim", "retir", "envoy", "paiem", "paie", "achet", "soumett", "effac",
        "elimin", "borr", "enviar", "pagar", "compra", "salir",
        "losch", "entfern", "absenden", "bezahl", "kauf", "beend",
        "cancella", "rimuov", "invia", "paga", "acquist", "esci",
        "excluir", "sair", "verwijder", "verzend", "betaal", "koop", "afsluit",
        "discard", "uninstall", "overwrit", "empty", "shut", "restart",
        "sell", "transfer", "checkout", "subscrib"
    ]
    private static let scriptStems = ["削除", "删除", "刪除", "送信", "发送", "發送", "購入", "购买", "支払", "支付", "終了", "退出", "삭제", "보내기", "결제",
                                      "ゴミ箱", "废纸篓", "廢紙簍", "휴지통", "移除", "消去", "破棄", "丢弃", "捨棄", "清空"]
    private static let phrases = ["don't save", "don’t save", "dont save", "do not save", "place order", "place your order", "complete order", "order now",
                                 "accept terms", "i agree", "agree and", "accept and"]
    private static let shellApps: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty",
        "io.alacritty", "co.zeit.hyper", "com.github.wez.wezterm", "com.raphaelamorim.rio", "org.tabby",
        "com.apple.scripteditor2", "com.apple.automator"
    ]
    /// Apps whose links come from other people, so a click is a decision for the user.
    private static let linkGuardedApps: Set<String> = ["com.apple.mail", "com.apple.mobilesms", "com.apple.preview", "com.microsoft.outlook"]
    private static let passwordWords = ["password", "passcode", "passwort", "contrasena", "mot de passe", "senha", "wachtwoord", "パスワード", "密码", "密碼", "비밀번호"]

    static func isDestructive(_ texts: String...) -> Bool { isDestructive(texts) }

    static func isDestructive(_ texts: [String]) -> Bool {
        texts.contains { text in
            let folded = text.folded
            if scriptStems.contains(where: folded.contains) || phrases.contains(where: folded.contains) { return true }
            let words = folded.split { !$0.isLetter && !$0.isNumber }
            return words.contains { word in stems.contains { word.hasPrefix($0) } }
        }
    }

    /// A link in Mail, Messages or a PDF viewer can be phishing, so Rick shows the address and the user decides.
    static func isGuardedLink(bundleID: String, role: String) -> Bool {
        role == "AXLink" && linkGuardedApps.contains(bundleID.lowercased())
    }

    /// A field a person would call a password, even if the app did not mark it secure.
    static func isPasswordLike(_ node: UINode) -> Bool {
        isPasswordLike(text: [node.title, node.desc, node.identifier, node.placeholder].joined(separator: " "))
    }

    static func isPasswordLike(text: String) -> Bool {
        let folded = text.folded
        return passwordWords.contains { folded.contains($0.folded) }
    }

    /// Chords that end work or discard files. A bare delete key removes the selected item in most list views.
    static func isDestructiveChord(_ chord: String) -> Bool {
        let parts = Set(chord.uppercased().split(separator: "+").map(String.init))
        if !parts.isDisjoint(with: ["DELETE", "BACKSPACE", "FORWARDDELETE"]) { return true }
        return parts.contains("Q") && (parts.contains("CMD") || parts.contains("COMMAND"))
    }

    /// Return, Enter and Space activate the focused or default button.
    static func activatesFocus(_ chord: String) -> Bool {
        let key = chord.uppercased().split(separator: "+").last.map(String.init)
        return key == "RETURN" || key == "ENTER" || key == "SPACE"
    }

    /// Text typed into these runs as a command once Return follows, so it needs the shell tool's approval.
    static func isShellApp(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return shellApps.contains(id) || id.hasPrefix("dev.warp.")
    }

    /// Embedded terminals, such as an editor's panel, are only visible through the focused element.
    static func isShellInput(bundleID: String, node: UINode?) -> Bool {
        isShellApp(bundleID) || (node.map { [$0.title, $0.desc, $0.identifier].joined(separator: " ").folded.contains("terminal") } ?? false)
    }
}

/// Calls and time for one chat turn, shared by the accessibility and visual tools.
@MainActor
public final class ComputerBudget {
    public static let callLimit = 60
    public static let timeLimit = Duration.seconds(600)
    private var remaining: Int
    private let deadline: ContinuousClock.Instant

    public init(calls: Int = callLimit, time: Duration = timeLimit) { remaining = calls; deadline = .now + time }

    var expired: Bool { ContinuousClock.now >= deadline }
    var exhausted: Bool { remaining <= 0 || expired }

    func spend() throws {
        guard !exhausted else {
            throw ChatError.invalidRequest("Computer use reached its limit for this turn (\(Self.callLimit) calls or 10 minutes). Report progress to the user.")
        }
        remaining -= 1
    }
}

/// The apps a person approved, kept by whoever outlives one consent, such as a conversation, so its next turn does not ask again.
@MainActor
public final class AppGrants {
    fileprivate var bundleIDs: Set<String> = []
    public init() {}
}

/// Per-task, per-app permission. The first action in an app asks once; later actions in that app during
/// the same task, or while the same `AppGrants` is passed in, do not. Destructive actions ask every time. The `Approver` behind the closures remembers an
/// "Always allow" per app (`computer.app#system@<bundle ID>`, `computer.act#destructive@<bundle ID>`), so a new task does not ask again.
/// A refusal denies that action only. An app on `SensitiveAppList` asks on every call through `approveSensitive` instead, and nothing about it is remembered.
@MainActor
public final class AppConsent {
    private let grants: AppGrants
    private var inFlight: [String: Task<Void, any Error>] = [:]
    /// Set where tasks must not share an app. Without it any number of consents may use the same app.
    var claims: AppClaims?
    private let approveApp: ApprovalPrompt
    private let approveAction: ApprovalPrompt
    private let approveSensitive: ApprovalPrompt
    private let sensitiveIDs: @MainActor @Sendable () -> [String]

    /// `approveSensitive` must not remember its answer; without one the action approval stands in. `sensitiveIDs` is read at each call, so a change in Settings applies at once.
    public init(approveApp: @escaping ApprovalPrompt, approveAction: @escaping ApprovalPrompt, approveSensitive: ApprovalPrompt? = nil,
                sensitiveIDs: @escaping @MainActor @Sendable () -> [String] = { [] }, grants: AppGrants = AppGrants()) {
        self.grants = grants
        self.approveApp = approveApp; self.approveAction = approveAction; self.approveSensitive = approveSensitive ?? approveAction; self.sensitiveIDs = sensitiveIDs
    }

    func isAllowed(_ bundleID: String) -> Bool { grants.bundleIDs.contains(bundleID) }

    /// The task is over, so another may use its apps.
    func releaseClaims() { claims?.release(by: self) }

    /// Returns when the action may run. A refusal denies that action only.
    func authorize(bundleID: String, appName: String, action: String, destructiveTarget: String? = nil, detail: String = "") async throws {
        try claims?.claim(bundleID, app: appName, by: self)
        let extra = detail.isEmpty ? "" : "\n\n" + detail
        if SensitiveAppList(extra: sensitiveIDs()).covers(bundleID: bundleID, name: appName) {
            return try await askSensitive(appName, action: destructiveTarget.map { "\(action) (target: \($0))" } ?? action, detail: extra, scope: bundleID)
        }
        if let target = destructiveTarget {
            try await ask(approveAction, String(localized: "Rick wants to \(action) in \(appName).\n\nTarget: \(target)\n\nThis looks destructive or irreversible, or can run commands.", bundle: .module, comment: "Approval prompt shown before Rick acts in an app") + extra, scope: bundleID)
        } else if !grants.bundleIDs.contains(bundleID) {
            try await ask(approveApp, String(localized: "Allow Rick to control \(appName) for this task?\n\nFirst action: \(action).\(extra)\n\nRick may click, type and use shortcuts in this app until the task ends. Use Stop to cancel.", bundle: .module, comment: "Approval prompt shown before Rick acts in an app; the third argument is optional detail"), scope: bundleID)
            grants.bundleIDs.insert(bundleID)
        }
    }

    /// An app launched by name was approved under that name; its bundle ID is the same decision.
    func remember(bundleID: String) {
        guard !SensitiveAppList(extra: sensitiveIDs()).covers(bundleID: bundleID, name: "") else { return }
        grants.bundleIDs.insert(bundleID)
    }

    /// Like `authorize` for the first use of an app, but concurrent first uses share one prompt.
    func authorizeApp(bundleID: String, appName: String, action: String) async throws {
        try claims?.claim(bundleID, app: appName, by: self)
        if SensitiveAppList(extra: sensitiveIDs()).covers(bundleID: bundleID, name: appName) {
            return try await askSensitive(appName, action: action, detail: "", scope: bundleID)
        }
        guard !grants.bundleIDs.contains(bundleID) else { return }
        if let pending = inFlight[bundleID] {
            do { return try await pending.value }
            catch is CancellationError {
                // The caller who raised the prompt left; this one is still waiting, so it asks again.
                try Task.checkCancellation()
                if inFlight[bundleID] == pending { inFlight[bundleID] = nil }
                return try await authorizeApp(bundleID: bundleID, appName: appName, action: action)
            }
        }
        let prompt = Task { @MainActor in
            try await ask(approveApp, String(localized: "Use \(appName)?\n\nFirst action: \(action).\n\nRick works in the background first and checks the result. If an app ignores that, and Settings allows it, Rick may bring the app to the front and use your mouse and keyboard, and it stops if you touch them. Use Stop to cancel.", bundle: .module, comment: "Approval prompt shown before Rick acts in an app"), scope: bundleID)
            grants.bundleIDs.insert(bundleID)
        }
        inFlight[bundleID] = prompt
        defer { inFlight[bundleID] = nil }
        try await withTaskCancellationHandler { try await prompt.value } onCancel: { prompt.cancel() }
    }

    /// System Settings is an ordinary app except while a window shows a pane that grants permissions.
    func authorizePane(bundleID: String, appName: String, windowTitle: String, sidebarIDs: [String] = [], action: String) async throws {
        let list = SensitiveAppList(extra: sensitiveIDs())
        guard !list.covers(bundleID: bundleID, name: appName), list.coversPane(bundleID: bundleID, title: windowTitle, sidebarIDs: sidebarIDs) else { return }
        try await askSensitive("\(appName), \(windowTitle)", action: action, detail: "", scope: bundleID + "/" + windowTitle)
    }

    private func askSensitive(_ name: String, action: String, detail: String, scope: String) async throws {
        try await ask(approveSensitive, String(localized: "Sensitive app: \(name)\n\nRick wants to \(action).\(detail)\n\nThis can expose passwords, move money or change what Rick may control, so Rick asks every time. Use Stop to cancel.", bundle: .module, comment: "Approval prompt shown before Rick acts in an app; the third argument is optional detail"), scope: scope)
    }

    private func ask(_ approve: ApprovalPrompt, _ message: String, scope: String) async throws {
        guard await ApprovalScope.$current.withValue(scope, operation: { await approve(message) }) else {
            // Cancelling the prompt answers it with no, which is not the user's decision.
            try Task.checkCancellation()
            throw ChatError.declined("Computer action declined. Do not retry it unless the user asks.")
        }
        try Task.checkCancellation()
    }
}
