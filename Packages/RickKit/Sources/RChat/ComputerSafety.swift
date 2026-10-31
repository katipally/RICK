import Foundation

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
        "discard", "uninstall", "overwrit", "empty", "shut", "restart"
    ]
    private static let scriptStems = ["削除", "删除", "刪除", "送信", "发送", "發送", "購入", "购买", "支払", "支付", "終了", "退出", "삭제", "보내기", "결제",
                                      "ゴミ箱", "废纸篓", "廢紙簍", "휴지통", "移除", "消去", "破棄", "丢弃", "捨棄", "清空"]
    private static let phrases = ["don't save", "don’t save", "dont save", "do not save"]
    private static let shellApps: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty",
        "io.alacritty", "co.zeit.hyper", "com.github.wez.wezterm", "com.raphaelamorim.rio", "org.tabby",
        "com.apple.scripteditor2", "com.apple.automator"
    ]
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
    public static let callLimit = 40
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

/// Per-task, per-app permission. The first action in an app asks once; later actions in that app during
/// the same task do not. Destructive actions ask every time.
@MainActor
public final class AppConsent {
    private var allowed: Set<String> = []
    private(set) var denied = false
    private let approveApp: ComputerUseSession.Approval
    private let approveAction: ComputerUseSession.Approval

    public init(approveApp: @escaping ComputerUseSession.Approval, approveAction: @escaping ComputerUseSession.Approval) {
        self.approveApp = approveApp; self.approveAction = approveAction
    }

    func isAllowed(_ bundleID: String) -> Bool { allowed.contains(bundleID) }

    /// Returns when the action may run. A refusal ends computer use for the rest of the task.
    func authorize(bundleID: String, appName: String, action: String, destructiveTarget: String? = nil, detail: String = "") async throws {
        guard !denied else { throw ChatError.declined("Computer actions were declined for this task. Do not retry unless the user asks.") }
        let extra = detail.isEmpty ? "" : "\n\n" + detail
        if let target = destructiveTarget {
            try await ask(approveAction, "Rick wants to \(action) in \(appName).\n\nTarget: \(target)\n\nThis looks destructive or irreversible, or can run commands.\(extra)")
        } else if !allowed.contains(bundleID) {
            try await ask(approveApp, "Allow Rick to control \(appName) for this task?\n\nFirst action: \(action).\(extra)\n\nRick may click, type and use shortcuts in this app until the task ends. Use Stop to cancel.")
            allowed.insert(bundleID)
        }
    }

    private func ask(_ approve: ComputerUseSession.Approval, _ message: String) async throws {
        guard await approve(message) else {
            denied = true
            throw ChatError.declined("Computer action declined. No further computer actions will run in this task.")
        }
        try Task.checkCancellation()
    }
}
