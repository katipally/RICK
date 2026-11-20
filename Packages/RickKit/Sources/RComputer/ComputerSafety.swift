import Foundation
import RChat

enum ComputerSafety {
    /// Word stems, folded for case and accents, in the languages Mac UIs ship most. A stem matches the start
    /// of any word, so "Deleting…" and "Supprimer" both ask.
    private static let stems: Set<String> = paymentStems.union(quitStems).union([
        "delet", "remov", "submit", "eras",
        "supprim", "retir", "soumett", "effac",
        "elimin", "enviar",
        "losch", "entfern", "absenden",
        "cancella", "rimuov",
        "excluir", "verwijder", "verzend",
        "discard", "uninstall", "overwrit", "restart",
        "transfer"
    ])
    /// The stems of moving money, which ask even on Auto. "transfer" is not one: it also names a file transfer, so only the phrases below count.
    private static let paymentStems: Set<String> = ["purchas", "paiem", "paie", "achet", "pagar", "compra", "bezahl", "kauf", "acquist", "betaal", "koop", "checkout", "subscrib", "donat", "donativ"]
    private static let quitStems: Set<String> = ["quit", "salir", "beend", "esci", "sair", "afsluit"]
    private static let paymentWords: Set<String> = ["pay", "pays", "paying", "buy", "buying", "paga", "pago", "payment", "zahlung", "pagamento", "betaling", "upgrade", "reserve", "reserver", "reservar", "prenota", "buchen", "spenden", "donar", "pujar"]
    private static let paymentPhrases = ["place order", "place your order", "complete order", "order now", "send money", "transfer money", "transfer funds", "wire transfer", "bank transfer",
                                         "submit order", "submit your order", "confirm order", "confirm your order", " book now", " book this", " book your", "place bid", "place a bid",
                                         "faire un don", "passer la commande", "valider la commande", "hacer pedido", "realizar pedido", "jetzt bestellen", "gebot abgeben", "ordina ora", "conferma ordine"]
    private static let paymentScriptStems = ["購入", "购买", "支払", "支付", "결제", "付款", "寄付", "捐款", "기부"]
    private static let quitScriptStems = ["終了", "退出"]
    /// Words that are a verb only when whole: "send" must not match "Sender" or "Send to Back", "pay" not "Payload", "borrar" (delete) not "borrador" (draft), "envoyer" not the "Envoyés" folder.
    private static let words: Set<String> = paymentWords.union([
        "send", "sending", "sends", "sell", "selling", "shut",
        "envoyer", "borrar", "borra", "borrado", "borrada", "invia", "inviare"
    ])
    /// Cut out before matching, because the words in them name something else.
    private static let harmless = ["send to back", "send to front", "send backward", "send forward", "send later", "send a copy",
                                   "送信済", "送信履歴", "已发送", "已發送", "보낸"]
    private static let scriptStems = paymentScriptStems + quitScriptStems + ["削除", "删除", "刪除", "送信", "发送", "發送", "삭제", "보내기", "移除", "消去", "破棄", "丢弃", "捨棄", "清空"]
    /// A phrase that starts with a space matches only at the start of a word.
    /// Moving to the trash or emptying it is destructive; a button or sidebar item that only names the Trash folder is not.
    private static let phrases = paymentPhrases + ["don't save", "don’t save", "dont save", "do not save",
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

    private static let trashTitles = Set(["Trash", FileManager.default.displayName(atPath: NSHomeDirectory() + "/.Trash")])

    /// A drop on the Trash: its Dock item, or a Finder window that shows it.
    static func isTrashDrop(subrole: String, bundleID: String, windowTitle: String) -> Bool {
        subrole == "AXTrashDockItem" || (bundleID == "com.apple.finder" && trashTitles.contains(windowTitle))
    }

    static func isDestructive(_ texts: [String]) -> Bool {
        matches(texts, stems: stems, words: words, phrases: phrases, scripts: scriptStems)
    }

    /// A step that moves money. Narrower than `isDestructive`, because this one asks even on Auto.
    static func isPayment(_ texts: [String]) -> Bool {
        matches(texts, stems: paymentStems, words: paymentWords, phrases: paymentPhrases, scripts: paymentScriptStems)
    }

    /// A control or menu item that quits an app.
    static func isQuit(_ texts: [String]) -> Bool {
        matches(texts, stems: quitStems, words: [], phrases: [], scripts: quitScriptStems)
    }

    /// O(total text x list sizes), all small.
    private static func matches(_ texts: [String], stems: Set<String>, words: Set<String>, phrases: [String], scripts: [String]) -> Bool {
        texts.contains { text in
            let folded = harmless.reduce(text.folded) { $0.replacingOccurrences(of: $1, with: " ") }
            if scripts.contains(where: folded.contains) || phrases.contains(where: (" " + folded).contains) { return true }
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

    private static let addressFieldNames = ["address and search", "address_and_search", "address bar", "location bar", "urlbar", "smart search"]

    /// The field a browser takes a web address in, which no page field is called.
    static func isAddressField(_ node: UINode) -> Bool {
        let folded = [node.title, node.desc, node.identifier].joined(separator: " ").folded
        return addressFieldNames.contains { folded.contains($0) }
    }

    static func isQuitChord(_ chord: String) -> Bool {
        let parts = Set(chord.uppercased().split(separator: "+").map(String.init))
        return parts.contains("Q") && (parts.contains("CMD") || parts.contains("COMMAND"))
    }

    /// A chord held with Command or Control is a shortcut and types nothing into a field. Paste is the exception: it puts the clipboard into the focus.
    static func isShortcut(_ chord: String) -> Bool {
        let parts = chord.uppercased().split(separator: "+").map(String.init)
        return !Set(parts).isDisjoint(with: ["CMD", "COMMAND", "CTRL", "CONTROL"]) && parts.last != "V"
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

/// Calls and time for one chat turn, shared by the accessibility and visual tools. The turn spends one call per act, so `callLimit` covers a long multi-app goal.
/// The clock starts at the first spend, so time the model spends before it touches the computer is not charged to the computer. The limit stays inside the working time a long turn gets (`TurnBudget.lengthen`).
@MainActor
public final class ComputerBudget {
    public static let callLimit = 150
    public static let timeLimit = Duration.seconds(30 * 60)
    private var remaining: Int
    private let window: Duration
    private let calls: Int
    private var deadline: ContinuousClock.Instant?

    public init(calls: Int = callLimit, time: Duration = timeLimit) { remaining = calls; self.calls = calls; window = time }

    var expired: Bool { deadline.map { ContinuousClock.now >= $0 } ?? false }
    var exhausted: Bool { remaining <= 0 || expired }

    static let warnShare = 0.8
    private var warned = false

    /// A note to add to a reply, once, when `warnShare` of the calls or of the time is used.
    func warning() -> String? {
        guard !warned, let deadline, Double(calls - remaining) >= Self.warnShare * Double(calls) || ContinuousClock.now >= deadline - window * (1 - Self.warnShare) else { return nil }
        warned = true
        return "Computer budget \(Int(Self.warnShare * 100))% used: finish the current part, then report what is done, verified and left."
    }

    func spend() throws {
        guard !exhausted else {
            throw ChatError.invalidRequest("Computer use reached its limit for this turn (\(calls) calls or \(window.components.seconds / 60) minutes of use). Report what is done, what you verified and what is left.")
        }
        deadline = deadline ?? .now + window
        remaining -= 1
    }
}

/// What every action in an app asks, through `AppControlGate`: nothing while "Let Rick control apps" is on, which refuses every action when off.
/// A destructive action or a script app asks every time, but the approver's Auto mode and session pass answer it. Four things ask even then, with the reason on the card:
/// a payment step, a banking or password-manager app (or a privacy pane), and quitting an app that has unsaved work. Nothing about any of them is remembered.
/// A refusal denies that action only.
@MainActor
public final class AppConsent {
    private let gate: AppControlGate
    /// Set where tasks must not share an app. Without it any number of consents may use the same app.
    var claims: AppClaims?

    /// `controlOn` says whether "Let Rick control apps" is on; while it is off every action is refused.
    /// `approveSensitive` must not remember its answer; without one the action approval stands in. `sensitiveIDs` is read at each call, so a change in Settings applies at once.
    public init(approveAction: @escaping ApprovalPrompt, approveSensitive: ApprovalPrompt? = nil,
                controlOn: @escaping @MainActor () -> Bool = { true }, sensitiveIDs: @escaping @MainActor @Sendable () -> [String] = { [] },
                unsavedWindows: @escaping @Sendable (String) -> Int = UnsavedWork.windows) {
        gate = AppControlGate(isOn: controlOn, approveAction: approveAction, approveSensitive: approveSensitive ?? approveAction, sensitiveIDs: sensitiveIDs, unsavedWindows: unsavedWindows)
    }

    /// The task is over, so another may use its apps.
    func releaseClaims() { claims?.release(by: self) }

    /// Returns when the action may run. A refusal denies that action only.
    func authorize(bundleID: String, appName: String, action: String, destructiveTarget: String? = nil, detail: String = "", payment: Bool = false, quits: Bool = false) async throws {
        try claims?.claim(bundleID, app: appName, by: self)
        let extra = detail.isEmpty ? "" : "\n\n" + detail
        let summary = destructiveTarget.map { String(localized: "Rick wants to \(action) in \(appName).\n\nTarget: \($0)\n\nThis looks destructive or irreversible, or can run commands.", bundle: .module, comment: "Approval prompt shown before Rick acts in an app") } ?? String(localized: "Rick wants to \(action).", bundle: .module, comment: "Approval prompt shown before Rick acts in a sensitive app")
        try await gate.authorize(bundleID: bundleID, appName: appName, risk: destructiveTarget == nil ? .write : .destructive, summary: summary + extra, payment: payment, quits: quits)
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
        try await gate.askSensitive("\(appName), \(windowTitle)", summary: String(localized: "Rick wants to \(action).", bundle: .module, comment: "Approval prompt shown before Rick acts in a sensitive app"), scope: bundleID + "/" + windowTitle,
                                  always: String(localized: "Privacy & Security settings", bundle: .module, comment: "Why an approval card is shown even on Auto, before the app's name"))
    }
}
