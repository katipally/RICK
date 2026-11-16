import Foundation
import RChat

enum ComputerSafety {
    /// Word stems, folded for case and accents, in the languages Mac UIs ship most. A stem matches the start
    /// of any word, so "Deleting…" and "Supprimer" both ask.
    private static let stems: Set<String> = [
        "delet", "remov", "purchas", "submit", "quit", "eras",
        "supprim", "retir", "paiem", "paie", "achet", "soumett", "effac",
        "elimin", "enviar", "pagar", "compra", "salir",
        "losch", "entfern", "absenden", "bezahl", "kauf", "beend",
        "cancella", "rimuov", "acquist", "esci",
        "excluir", "sair", "verwijder", "verzend", "betaal", "koop", "afsluit",
        "discard", "uninstall", "overwrit", "restart",
        "transfer", "checkout", "subscrib"
    ]
    /// Words that are a verb only when whole: "send" must not match "Sender" or "Send to Back", "pay" not "Payload", "borrar" (delete) not "borrador" (draft), "envoyer" not the "Envoyés" folder.
    private static let words: Set<String> = [
        "send", "sending", "sends", "pay", "pays", "paying", "buy", "buying", "sell", "selling", "shut",
        "envoyer", "borrar", "borra", "borrado", "borrada", "invia", "inviare", "paga"
    ]
    /// Cut out before matching, because the words in them name something else.
    private static let harmless = ["send to back", "send to front", "send backward", "send forward", "send later", "send a copy",
                                   "送信済", "送信履歴", "已发送", "已發送", "보낸"]
    private static let scriptStems = ["削除", "删除", "刪除", "送信", "发送", "發送", "購入", "购买", "支払", "支付", "終了", "退出", "삭제", "보내기", "결제",
                                      "移除", "消去", "破棄", "丢弃", "捨棄", "清空"]
    /// Moving to the trash or emptying it is destructive; a button or sidebar item that only names the Trash folder is not.
    private static let phrases = ["don't save", "don’t save", "dont save", "do not save", "place order", "place your order", "complete order", "order now",
                                 "accept terms", "i agree", "agree and", "accept and",
                                 "move to trash", "move to bin", "move to recycle bin", "empty trash", "empty bin", "empty the trash", "empty recycle bin",
                                 "mover a la papelera", "vaciar papelera", "vaciar la papelera", "placer dans la corbeille", "vider la corbeille", "in den papierkorb", "papierkorb leeren",
                                 "sposta nel cestino", "svuota cestino", "verplaats naar prullenbak", "prullenbak legen", "mover para a lixeira", "esvaziar lixeira",
                                 "ゴミ箱に入れ", "ゴミ箱に移動", "ゴミ箱を空", "移到废纸篓", "移到廢紙簍", "清倒废纸篓", "清倒廢紙簍", "휴지통으로", "휴지통 비우기"]
    private static let shellApps = KnownApps.terminals.union(["com.apple.scripteditor2", "com.apple.automator"])
    /// Apps whose links come from other people, so a click is a decision for the user.
    private static let linkGuardedApps: Set<String> = ["com.apple.mail", "com.apple.mobilesms", "com.apple.preview", "com.microsoft.outlook"]
    private static let passwordWords = ["password", "passcode", "passwort", "contrasena", "mot de passe", "senha", "wachtwoord", "パスワード", "密码", "密碼", "비밀번호"]

    static func isDestructive(_ texts: String...) -> Bool { isDestructive(texts) }

    static func isDestructive(_ texts: [String]) -> Bool {
        texts.contains { text in
            let folded = harmless.reduce(text.folded) { $0.replacingOccurrences(of: $1, with: " ") }
            if scriptStems.contains(where: folded.contains) || phrases.contains(where: folded.contains) { return true }
            return folded.split { !$0.isLetter && !$0.isNumber }.contains { word in words.contains(String(word)) || stems.contains { word.hasPrefix($0) } }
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

/// What every action in an app asks, through `AppControlGate`: nothing while "Let Rick control apps" is on, which refuses every action when off, and every time for a sensitive app or a destructive action.
/// A destructive action (`computer.act#destructive@<bundle ID>`) is askEveryTime in the `Approver` behind the closures, so no mode, "Always allow" or timed grant covers it.
/// A refusal denies that action only. An app on `SensitiveAppList` asks on every call through `approveSensitive`, and nothing about it is remembered.
@MainActor
public final class AppConsent {
    private let gate: AppControlGate
    /// Set where tasks must not share an app. Without it any number of consents may use the same app.
    var claims: AppClaims?

    /// `controlOn` says whether "Let Rick control apps" is on; while it is off every action is refused.
    /// `approveSensitive` must not remember its answer; without one the action approval stands in. `sensitiveIDs` is read at each call, so a change in Settings applies at once.
    public init(approveAction: @escaping ApprovalPrompt, approveSensitive: ApprovalPrompt? = nil,
                controlOn: @escaping @MainActor () -> Bool = { true }, sensitiveIDs: @escaping @MainActor @Sendable () -> [String] = { [] }) {
        gate = AppControlGate(isOn: controlOn, approveAction: approveAction, approveSensitive: approveSensitive ?? approveAction, sensitiveIDs: sensitiveIDs)
    }

    /// The task is over, so another may use its apps.
    func releaseClaims() { claims?.release(by: self) }

    /// Returns when the action may run. A refusal denies that action only.
    func authorize(bundleID: String, appName: String, action: String, destructiveTarget: String? = nil, detail: String = "") async throws {
        try claims?.claim(bundleID, app: appName, by: self)
        let extra = detail.isEmpty ? "" : "\n\n" + detail
        let summary = destructiveTarget.map { String(localized: "Rick wants to \(action) in \(appName).\n\nTarget: \($0)\n\nThis looks destructive or irreversible, or can run commands.", bundle: .module, comment: "Approval prompt shown before Rick acts in an app") } ?? String(localized: "Rick wants to \(action).", bundle: .module, comment: "Approval prompt shown before Rick acts in a sensitive app")
        try await gate.authorize(bundleID: bundleID, appName: appName, risk: destructiveTarget == nil ? .write : .destructive, summary: summary + extra)
    }

    /// Returns when Rick may bring the app forward and use the user's mouse and keyboard for `action`. A sensitive app asks every time.
    func authorizeReal(bundleID: String, appName: String, action: String) async throws {
        try await gate.authorize(bundleID: bundleID, appName: appName, risk: .write, summary: String(localized: "Rick wants to take over your mouse and keyboard to \(action).", bundle: .module, comment: "Approval prompt shown before Rick uses the real mouse and keyboard in a sensitive app"))
    }

    /// Whether the app is asked about every time, so no remembered or automatic answer covers it.
    func isSensitive(bundleID: String, appName: String) -> Bool { gate.isSensitive(bundleID: bundleID, appName: appName) }

    /// Returns when Rick may use the app at all, which a sensitive app asks every time and "Let Rick control apps" being off refuses.
    func authorizeApp(bundleID: String, appName: String, action: String) async throws {
        try claims?.claim(bundleID, app: appName, by: self)
        try await gate.authorize(bundleID: bundleID, appName: appName, risk: .read, summary: String(localized: "Rick wants to \(action).", bundle: .module, comment: "Approval prompt shown before Rick acts in a sensitive app"))
    }

    /// System Settings is an ordinary app except while a window shows a pane that grants permissions.
    func authorizePane(bundleID: String, appName: String, windowTitle: String, sidebarIDs: [String] = [], action: String) async throws {
        let list = gate.sensitiveList
        guard !list.covers(bundleID: bundleID, name: appName), list.coversPane(bundleID: bundleID, title: windowTitle, sidebarIDs: sidebarIDs) else { return }
        try await gate.askSensitive("\(appName), \(windowTitle)", summary: String(localized: "Rick wants to \(action).", bundle: .module, comment: "Approval prompt shown before Rick acts in a sensitive app"), scope: bundleID + "/" + windowTitle)
    }
}
