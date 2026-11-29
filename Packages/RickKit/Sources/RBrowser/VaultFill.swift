import Foundation
import FoundationModels
import RChat
import RToolsCore
import WebKit

/// A browser that can put a saved login into the sign-in form of the page it shows. The password goes from the vault to the page here and nowhere else.
public protocol CredentialFilling: Sendable {
    /// The https origin of the page now showing, or nil when no page is open or it is not https.
    func currentOrigin() async -> String?
    /// Fills the page's username and password fields and returns the names of the fields it filled. Throws, without a secret in its message, when the page is not on `origin`, has no sign-in form,
    /// or its form sends somewhere else. Submits nothing.
    func fillLogin(origin: String, username: String, password: String) async throws -> [String]
}

@Generable public struct VaultFillArguments: Sendable {
    @Guide(description: "Only when the site has several saved logins and the user named the account to use. Usually omitted.") public var username: String?
}

/// Model-blind sign-in: the model asks to fill the page in front of it and never sees or sends a secret. The login is found by the page's exact address, the user is asked every time,
/// and the result names only the fields filled.
public struct VaultFillTool: Tool {
    public static let toolName = "vault_fill"
    public let name = VaultFillTool.toolName
    public let description = "Fill the user's saved login (username and password) into the sign-in form on the page Rick's browser is showing. Pass no secrets: Rick finds the login itself by the page's exact address and you never see it. It fills only and does not submit, so press the sign-in button with browse afterwards. The user is asked each time. Only on https pages, and only if a login is saved for that exact site; otherwise ask the user to sign in themselves."
    let gate: ToolGate
    let browser: any CredentialFilling
    let vault: BrowserVault

    public init(gate: ToolGate, browser: any CredentialFilling, vault: BrowserVault = BrowserVault()) { self.gate = gate; self.browser = browser; self.vault = vault }

    private struct Filled: Encodable { let filled: [String], origin: String }

    public func call(arguments a: VaultFillArguments) async throws -> String {
        guard let origin = await browser.currentOrigin() else {
            throw ChatError.invalidRequest("No https page is open. Use browse open with the site's sign-in page first. Saved logins are only filled on https pages.")
        }
        var chosen: String?
        let vault = vault
        return try await gate.run(name, "fill", origin, ask: {
            let users = try await Task.detached { try vault.logins(for: origin) }.value
            guard !users.isEmpty else {
                throw ChatError.invalidRequest("No login is saved for \(origin). Ask the user to sign in themselves, or to import their passwords in Settings, Browser data.")
            }
            let user = a.username.flatMap { wanted in users.first { $0.caseInsensitiveCompare(wanted) == .orderedSame } } ?? users[0]
            chosen = user
            return ToolGate.Ask("Fill the saved login for \(user) into the sign-in form on \(origin)", .externalEffect, askEveryTime: true, alwaysAsk: String(localized: "Saved password", comment: "Why an approval card is shown even on Auto"))
        }) {
            guard let user = chosen, let credential = try await Task.detached(operation: { try vault.credential(origin: origin, username: user) }).value else {
                throw ChatError.invalidRequest("The saved login could not be read from the Keychain.")
            }
            let filled = try await browser.fillLogin(origin: origin, username: credential.username, password: credential.password)
            return String(decoding: try JSONEncoder().encode(Filled(filled: filled, origin: origin)), as: UTF8.self) + "\nNothing was submitted. Use browse to press the sign-in button."
        }
    }
}

extension WebKitBrowser: CredentialFilling {
    /// A world of its own, so no page script can read what is passed in or the helpers defined here.
    private static let vaultWorld = WKContentWorld.world(name: "rick-vault")

    /// Arguments `expected`, `username`, `password`. The page must still be on `expected`; the form must not send anywhere else (read from the attribute, because a field named `action` can shadow `form.action`);
    /// the username goes in the nearest text field before the password, or alone on a page that only asks for it. The native setter plus input and change events make frameworks that track values see the change.
    private static let fillScript = """
        const fail = message => JSON.stringify({ error: message });
        if (location.origin.toLowerCase() !== expected) return fail("The page is no longer on the address this login was saved for.");
        const shown = e => { const r = e.getBoundingClientRect(), s = getComputedStyle(e); return r.width > 0 && r.height > 0 && s.visibility !== "hidden" && s.display !== "none"; };
        const textual = e => ["text", "email", "tel", ""].includes((e.getAttribute("type") || "").toLowerCase());
        const set = (e, v) => { Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set.call(e, v); e.dispatchEvent(new Event("input", { bubbles: true })); e.dispatchEvent(new Event("change", { bubbles: true })); };
        const inputs = [...document.querySelectorAll("input")].filter(e => !e.disabled && !e.readOnly && shown(e));
        const secret = inputs.find(e => e.type === "password");
        let user;
        if (secret) {
            const near = secret.form ? inputs.filter(e => e.form === secret.form) : inputs;
            user = near.slice(0, near.indexOf(secret)).reverse().find(textual);
        } else {
            user = inputs.find(e => textual(e) && /user|email|login/i.test((e.getAttribute("autocomplete") || "") + e.type + e.name));
        }
        if (!secret && !user) return fail("No sign-in fields were found on this page.");
        const form = (secret || user).form, action = form && form.getAttribute("action");
        if (action) {
            let target;
            try { target = new URL(action, location.href).origin.toLowerCase(); } catch (e) { target = ""; }
            if (target !== expected) return fail("This form sends somewhere other than this site, so nothing was filled.");
        }
        const filled = [];
        if (user) { set(user, username); filled.push("username"); }
        if (secret) { set(secret, password); filled.push("password"); }
        return JSON.stringify({ filled });
        """

    public func currentOrigin() async -> String? {
        presence.webView?.url.flatMap { BrowserVault.origin(of: $0.absoluteString) }
    }

    @MainActor private static func runFill(on web: WKWebView, _ values: [String: String]) async throws -> String? {
        try await web.callAsyncJavaScript(fillScript, arguments: values, in: nil, contentWorld: vaultWorld) as? String
    }

    public func fillLogin(origin: String, username: String, password: String) async throws -> [String] {
        if let reason = presence.pausedBy { throw WebKitError.paused(reason) }
        guard let web = presence.webView, let page = web.url.flatMap({ BrowserVault.origin(of: $0.absoluteString) }), page == origin else {
            throw ChatError.invalidRequest("The page is not on the address this login was saved for.")
        }
        let values = ["expected": origin, "username": username, "password": password]
        let raw: String? = try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask { try await Self.runFill(on: web, values) }
            group.addTask { try await Task.sleep(for: .seconds(10)); throw WebKitError.timedOut(seconds: 10) }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        guard let raw, let result = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { throw ChatError.invalidRequest("The page did not answer. Read it again.") }
        if let message = result["error"] as? String { throw ChatError.invalidRequest(message) }
        return result["filled"] as? [String] ?? []
    }
}
