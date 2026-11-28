import Foundation
import RChat
import RToolsCore

package struct PageState: Sendable, Equatable {
    package var tab: String
    package var title: String
    package var url: String
    package var notes: [String] = []

    package init(tab: String, title: String, url: String, notes: [String] = []) { self.tab = tab; self.title = title; self.url = url; self.notes = notes }

    package var text: String { ["[\(tab)] \(title.nonEmpty ?? "(untitled)")", url].joined(separator: "\n") + notes.map { "\n" + $0 }.joined() }
}

package struct PageSnapshot: Sendable, Equatable {
    package var state: PageState
    package var lines: [String]
    /// "password", "payment" or "passkey" when the page needs the user's own hands.
    package var handoff: String?
    package var cut: Bool
    /// The plain clickable cap when the page has more such elements than the list holds (the ones past it are not shown), else 0.
    package var capped = 0

    package init(state: PageState, lines: [String], handoff: String? = nil, cut: Bool, capped: Int = 0) { self.state = state; self.lines = lines; self.handoff = handoff; self.cut = cut; self.capped = capped }
}

package struct ElementInfo: Sendable, Equatable {
    package var label: String
    package var tag: String
    package var type: String
    package var href: String
    package var submit: Bool
    package var secret: Bool
    package var formPassword: Bool
    package var handoff: String?
    package var host: String
    /// What a person sees on the element, which can differ from `label` when the page sets an aria-label.
    package var text = ""
    /// The names of the controls that submit this element's form, joined by " | ": what Enter in a field would press.
    package var formSubmits = ""

    package init(label: String, tag: String, type: String, href: String, submit: Bool, secret: Bool, formPassword: Bool, handoff: String? = nil, host: String, text: String = "", formSubmits: String = "") {
        self.label = label; self.tag = tag; self.type = type; self.href = href; self.submit = submit; self.secret = secret; self.formPassword = formPassword
        self.handoff = handoff; self.host = host; self.text = text; self.formSubmits = formSubmits
    }
}

/// A confirm or prompt a page opened and is waiting on; `host` is the page's `host:port`, the scope an approval covers.
package struct DialogInfo: Sendable, Equatable {
    package var kind: String
    package var message: String
    package var host: String

    package init(kind: String, message: String, host: String) { self.kind = kind; self.message = message; self.host = host }
}

package struct TabInfo: Sendable, Equatable {
    package var id: String
    package var title: String
    package var url: String
    package var current: Bool

    package init(id: String, title: String, url: String, current: Bool) { self.id = id; self.title = title; self.url = url; self.current = current }
}

/// The Sentinel check `browse` sets around a call so a page that navigates by itself is judged too.
package enum NavigationJudge {
    package typealias Judge = @Sendable (String) async -> String?
    /// Gets a host and answers nil to let the page go there, or the reason to stop it. Without one every page may go anywhere.
    @TaskLocal package static var judge: Judge?
}

/// What the `browse` tool needs from a browser. `ChromiumBrowser` and `WebKitBrowser` are the real ones; tests script a fake.
package protocol BrowserDriving: Sendable {
    func open(_ url: URL, newTab: Bool) async throws -> PageState
    func snapshot(fresh: Bool) async throws -> PageSnapshot
    func element(_ ref: String) async throws -> ElementInfo
    func click(_ ref: String) async throws -> PageState
    func type(_ ref: String, text: String, submit: Bool) async throws -> PageState
    func select(_ ref: String, option: String) async throws -> PageState
    func scroll(_ direction: String) async throws -> String
    func wait(text: String?, seconds: Double) async throws -> (found: Bool, state: PageState)
    func tabs() async throws -> [TabInfo]
    func switchTab(_ id: String) async throws -> PageState
    func closeTab(_ id: String) async throws
    func close() async
    /// Clears the tab to an empty page after a refused address. Best effort.
    func blank() async
    /// Throws when this route is not Rick's own browser window, so a refused action never reaches an approval card.
    func requireOwnWindow() async throws
    /// The visible part of the page as PNG data.
    func screenshot() async throws -> Data
    func hover(_ ref: String) async throws -> PageState
    func rightClick(_ ref: String) async throws -> PageState
    func doubleClick(_ ref: String) async throws -> PageState
    func drag(_ ref: String, to target: String) async throws -> PageState
    func upload(_ ref: String, file: URL) async throws -> PageState
    /// The dialog the current tab is waiting on, if any.
    func pendingDialog() async -> DialogInfo?
    func answerDialog(accept: Bool, text: String?) async throws -> PageState
}

extension BrowserDriving {
    package func blank() async { _ = try? await open(URL(string: "about:blank")!, newTab: false) }

    package static var ownWindowOnly: ChatError {
        ChatError.invalidRequest("This needs Rick's own browser window, and Rick is in your own browser now. Use close, then open the page again to use Rick's window.")
    }

    package func requireOwnWindow() async throws {}
    package func screenshot() async throws -> Data { throw Self.ownWindowOnly }
    package func hover(_ ref: String) async throws -> PageState { throw Self.ownWindowOnly }
    package func rightClick(_ ref: String) async throws -> PageState { throw Self.ownWindowOnly }
    package func doubleClick(_ ref: String) async throws -> PageState { throw Self.ownWindowOnly }
    package func drag(_ ref: String, to target: String) async throws -> PageState { throw Self.ownWindowOnly }
    package func upload(_ ref: String, file: URL) async throws -> PageState { throw Self.ownWindowOnly }
    package func pendingDialog() async -> DialogInfo? { nil }
    package func answerDialog(accept: Bool, text: String?) async throws -> PageState { throw Self.ownWindowOnly }
}

extension Page {
    /// `text` whole when short, else its start and end with the total length, so nothing is cut without saying so.
    package static func headTail(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return "\(text.prefix(limit * 2 / 3))...\(text.suffix(limit / 3)) (\(text.count) characters)"
    }
}

package enum BrowserURL {
    /// An address as the user approves it: whole when short, else its start and end with the length. A query is always named.
    package static func approval(_ url: URL, limit: Int = 300) -> String {
        let text = url.absoluteString, shown = Page.headTail(text, limit: limit)
        guard text.count > limit, let query = url.query else { return shown }
        return shown + " It includes a query of \(query.count) characters."
    }

    /// `host:port` in lower case, the unit a remembered approval and a local-address exemption are scoped to.
    package static func authority(_ url: URL) -> String {
        (url.host(percentEncoded: false) ?? "").lowercased() + (url.port.map { ":\($0)" } ?? "")
    }

    /// Whether `url` is on the public web: judged by its name and by every address the name resolves to.
    package static func isPublic(_ url: URL) async -> Bool {
        guard WebGuard.allows(url) else { return false }
        return await WebGuard.resolvesPublic(url)
    }

    /// A page address as the model sees it: no credentials, fragment or query values, which is where tokens live.
    package static func display(_ raw: String) -> String {
        guard var parts = URLComponents(string: raw) else { return Page.clip(raw, 120) }
        let hadQuery = parts.query != nil
        parts.query = nil; parts.fragment = nil; parts.user = nil; parts.password = nil
        return Page.clip((parts.string ?? raw) + (hadQuery ? "?..." : ""), 120)
    }

    /// `text` as an http(s) address, adding https when no scheme is given.
    package static func parse(_ text: String) throws -> URL {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count <= 2000, let url = URL(string: raw.contains("://") ? raw : "https://" + raw),
              ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil, url.user == nil, url.password == nil else {
            throw ChatError.invalidRequest("Provide an http or https address without a username or password.")
        }
        return url
    }
}

/// Best-effort signals for clicks that spend money, sign in, send or delete. Form structure is language independent;
/// the words cover English and the common verbs of other languages' buttons only by luck, so a miss falls back to the normal ask.
package enum BrowseRisk {

    package static func isRisky(_ element: ElementInfo) -> Bool {
        element.submit || element.formPassword || [element.label, element.text].contains(where: riskyWords)
            || element.href.lowercased().firstMatch(of: /\/(checkout|cart|pay|payment|billing|login|signin|sign-in|oauth|authorize|logout|delete|unsubscribe)\b/) != nil
    }

    package static func riskyWords(_ label: String) -> Bool {
        label.lowercased().firstMatch(of: /\b(buy|purchase|pay|payment|checkout|order|subscribe|donate|upgrade|book|reserve|tip|login|log in|sign in|signin|sign up|signup|register|create account|continue with|authorize|allow|grant|connect|verify|submit|send|post|publish|delete|remove|erase|cancel|confirm|transfer|withdraw|apply)\b/) != nil
    }

    package static func handoffMessage(_ kind: String) -> String {
        "This page asks for \(kind == "payment" ? "payment details" : kind == "passkey" ? "a passkey" : "a password"). Rick stops here and never enters these. Tell the user to finish it in the browser window, then ask them to say when done."
    }
}

/// The `[eN] kind "name" ...` lines of a snapshot, keyed by ref number.
package enum RefLines {
    package static func parse(_ lines: [String]) -> [Int: String] {
        var found: [Int: String] = [:]
        for line in lines { if let m = line.prefixMatch(of: /\[e(\d{1,5})\]\s/), let n = Int(m.1) { found[n] = line } }
        return found
    }

    /// Interactive lines that match `query`, best first: the whole name, then its start, then a part of it, then every word of the query in the name, then in the rest of the line.
    package static func find(_ query: String, in lines: [String], limit: Int) -> [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let words = q.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let scored: [(score: Int, line: String)] = parse(lines).sorted { $0.key < $1.key }.compactMap { _, line in
            let name = line.firstMatch(of: /"(.*?)"(?: |$)/)?.1.lowercased() ?? "", all = line.lowercased()
            let score = name == q ? 5 : name.hasPrefix(q) ? 4 : name.contains(q) ? 3 : words.allSatisfy(name.contains) ? 2 : words.allSatisfy(all.contains) ? 1 : 0
            return score > 0 ? (score, line) : nil
        }
        return scored.enumerated().sorted { ($1.element.score, $0.offset) < ($0.element.score, $1.offset) }.prefix(limit).map(\.element.line)
    }
}

/// Runs inside the page in an isolated world, so page scripts cannot see or alter it. A ref is stamped on its element as `data-rick-ref` by `inspect`, keeps its number across reads, and is only given to elements that have none.
package enum BrowserScript {
    package static let library = """
    (() => {
      const known = new Map();
      let next = 1;
      const SKIP = new Set(['SCRIPT','STYLE','NOSCRIPT','TEMPLATE','SVG','HEAD','IFRAME','CANVAS','VIDEO','AUDIO','OBJECT','EMBED','OPTION']);
      const TEXTUAL = new Set(['P','LI','TD','TH','DD','DT','BLOCKQUOTE','PRE','FIGCAPTION','SUMMARY','LABEL','CAPTION','H1','H2','H3','H4','H5','H6']);
      const ROLES = /^(button|link|tab|menuitem|menuitemcheckbox|menuitemradio|checkbox|radio|switch|combobox|textbox|searchbox)$/;
      const INTERACTIVE = 'a[href],button,input:not([type=hidden]),select,textarea,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=radio],[role=switch],[role=combobox],[role=textbox],[contenteditable=""],[contenteditable=true]';
      const clean = (s, n = 200) => { s = (s || '').replace(/\\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n) + '...' : s; };
      const shown = el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0 && getComputedStyle(el).visibility !== 'hidden'; };
      const safeURL = u => { try { const x = new URL(u); return x.origin + x.pathname + (x.search ? '?...' : ''); } catch (e) { return clean(u, 100); } };
      const OPAQUE = /tok|key|secret|auth|sig|sess|pass|code|sid|jwt|bearer|otp|nonce|csrf|state|hash/i;
      const linkURL = u => { try { const x = new URL(u); const q = [...x.searchParams].map(([k, v]) => k + '=' + (OPAQUE.test(k) || !/^[\\w.~-]{1,24}$/.test(v) ? '...' : v)).join('&'); return x.origin + x.pathname + (q ? '?' + q : ''); } catch (e) { return clean(u, 100); } };
      const kind = el => {
        const t = el.tagName, role = el.getAttribute('role'), ce = el.getAttribute('contenteditable');
        if (t === 'A' && el.hasAttribute('href')) return 'link';
        if (t === 'BUTTON' || role === 'button') return 'button';
        if (t === 'SELECT') return 'select';
        if (t === 'TEXTAREA' || ce === '' || ce === 'true') return 'textarea';
        if (t === 'INPUT') {
          const ty = (el.type || 'text').toLowerCase();
          if (ty === 'hidden') return null;
          if (['button', 'submit', 'reset', 'image'].includes(ty)) return 'button';
          return ty === 'checkbox' || ty === 'radio' ? ty : 'input';
        }
        return role && ROLES.test(role) ? role : null;
      };
      const nameOf = el => {
        const own = el.getAttribute('aria-label') || (el.labels && el.labels[0] && el.labels[0].innerText) || '';
        return own ? clean(own, 80) : visibleName(el);
      };
      const visibleName = el => {
        if (el.tagName === 'INPUT') {
          const ty = (el.type || '').toLowerCase();
          return clean((['button', 'submit', 'reset'].includes(ty) ? el.value : '') || el.placeholder || el.title || el.alt || el.name || el.id, 80);
        }
        const img = el.querySelector && el.querySelector('img[alt]');
        return clean(el.innerText || el.title || (img && img.alt) || el.placeholder || el.name || el.id, 80);
      };
      const wasPassword = new WeakSet();
      const SECRET_WORDS = /pass(word|wd|code|phrase)|(?<![a-z])(pwd|pin(code)?|ssn|cvv|cvc|otp|2fa|mfa)(?![a-z])|card.?num|security.?(code|answer)|social.?security|one.?time|verification.?code/i;
      const secret = el => {
        if (el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA') return false;
        if (el.type === 'password') wasPassword.add(el);
        const auto = (el.getAttribute('autocomplete') || '').toLowerCase();
        const words = [el.name, el.id, el.getAttribute('aria-label'), el.placeholder, el.title, el.labels && el.labels[0] && el.labels[0].innerText].join(' ').replace(/([a-z])([A-Z])/g, '$1 $2');
        return wasPassword.has(el) || /password|cc-|one-time-code|webauthn/.test(auto) || SECRET_WORDS.test(words);
      };
      const line = (el, k, i) => {
        const head = '[e' + i + '] ', n = nameOf(el);
        if (k === 'link') return head + 'link "' + n + '"' + (el.href ? ' -> ' + linkURL(el.href) : '');
        if (k === 'select') {
          const opts = [...el.options].slice(0, 12).map(o => clean(o.text, 30));
          const now = el.selectedOptions[0];
          return head + 'select "' + n + '" = "' + clean(now && now.text, 30) + '" options: ' + opts.join(' | ') + (el.options.length > 12 ? ' ...' : '');
        }
        if (k === 'checkbox' || k === 'radio') return head + k + ' "' + n + '"' + (el.checked ? ' checked' : '');
        if (k === 'input' || k === 'textarea') {
          const what = k === 'input' ? 'input:' + (el.type || 'text') : 'textarea';
          return head + what + ' "' + n + '"' + (secret(el) ? ' [secret: the user types this]' : el.value ? ' value="' + clean(el.value, 60) + '"' : '');
        }
        return head + k + ' "' + n + '"' + (el.disabled ? ' disabled' : '');
      };
      const handoff = () => {
        const some = (sel, test) => [...document.querySelectorAll(sel)].some(e => shown(e) && (!test || test(e)));
        if (some('input[autocomplete^="cc-"],input[name*="cardnumber" i],input[name*="card-number" i],input[name*="cvv" i],input[name*="cvc" i],input[id*="cardnumber" i]')
          || some('iframe', f => /stripe|adyen|braintree|paypal|checkout\\.com|squareup|pay\\.google|securepay/i.test(f.src))) return 'payment';
        if (some('input[type=password]')) return 'password';
        if (some('input[autocomplete*="webauthn"]')
          || some('button,a,[role=button]', e => (e.innerText || '').length < 80 && /(use|sign in with|log in with|continue with|create).{0,20}(passkey|security key)/i.test(e.innerText || ''))) return 'passkey';
        return null;
      };
      const unseen = (el, cs) => {
        if (+cs.opacity === 0) return true;
        if (cs.display === 'contents') return false;
        const r = el.getBoundingClientRect(), clipped = cs.overflowX !== 'visible' || cs.overflowY !== 'visible', placed = cs.position === 'absolute' || cs.position === 'fixed';
        return (placed && (r.right + scrollX <= 0 || r.bottom + scrollY <= 0)) || (clipped && (r.width <= 1 || r.height <= 1)) || /^inset\\((50|100)%/.test(cs.clipPath);
      };
      const inked = cs => cs.visibility !== 'hidden' && parseFloat(cs.fontSize) > 0 && cs.color !== 'rgba(0, 0, 0, 0)' && parseFloat(cs.textIndent) > -500;
      const stamp = (el, taken) => {
        let n = +el.getAttribute('data-rick-ref');
        const other = known.get(n);
        if (!(n >= 1 && n <= 99999) || taken.has(n) || (other && other !== el && other.isConnected)) { n = next++; el.setAttribute('data-rick-ref', n); }
        taken.add(n); known.set(n, el);
        return n;
      };
      // Interactive by behavior: an onclick attribute (page-set handlers are invisible from this world), tabindex >= 0, draggable, or a pointer cursor its parent does not already have, so only the outermost of a pointer area. Costs O(1) per element plus one querySelector on each candidate; at most LOOSE_CAP are listed.
      const LOOSE_CAP = 300;
      const behaves = (el, cs) => el.hasAttribute('onclick') || (el.hasAttribute('tabindex') && el.tabIndex >= 0) || el.getAttribute('draggable') === 'true' || (cs.cursor === 'pointer' && !(el.parentElement && getComputedStyle(el.parentElement).cursor === 'pointer'));
      const walk = (root, out, st) => {
        for (const el of root.children || []) {
          if (out.length >= 2000 || st.chars > 80000) { st.cut = true; return; }
          if (SKIP.has(el.tagName.toUpperCase()) || el.hidden || el.getAttribute('aria-hidden') === 'true') continue;
          const cs = getComputedStyle(el);
          if (cs.display === 'none') continue;
          let k = kind(el);
      if (!k && behaves(el, cs) && shown(el) && !el.querySelector(INTERACTIVE)) { if (st.loose++ < LOOSE_CAP) k = 'clickable'; else st.capped = true; }
          if (k) { if (shown(el)) add(out, st, line(el, k, stamp(el, st.taken))); continue; }
          if (unseen(el, cs)) continue;
          if (TEXTUAL.has(el.tagName) && !el.querySelector(INTERACTIVE)) {
            const t = inked(cs) ? clean(el.innerText, 300) : '';
            if (t) add(out, st, /^H[1-6]$/.test(el.tagName) ? '#'.repeat(+el.tagName[1]) + ' ' + t : t);
            continue;
          }
          const own = inked(cs) ? [...el.childNodes].filter(n => n.nodeType === 3).map(n => n.textContent).join(' ') : '';
          if (clean(own)) add(out, st, clean(own, 300));
          if (el.shadowRoot) walk(el.shadowRoot, out, st);
          walk(el, out, st);
        }
      };
      const add = (out, st, text) => { if (out[out.length - 1] !== text) { out.push(text); st.chars += text.length; } };
      const state = () => ({ title: clean(document.title, 120), url: safeURL(location.href) });
      const at = i => { const el = known.get(i) || document.querySelector('[data-rick-ref="' + i + '"]'); return el && el.isConnected ? el : null; };
      const renumber = () => {
        for (const [n, el] of known) if (!el.isConnected) known.delete(n);
        for (const el of document.querySelectorAll('[data-rick-ref]')) { const n = +el.getAttribute('data-rick-ref'); if (n <= 99999) next = Math.max(next, n + 1); }
      };
      return {
        inspect() { renumber(); const out = [], st = { chars: 0, cut: false, capped: false, taken: new Set(), loose: 0 }; if (document.body) walk(document.body, out, st); return { ...state(), lines: out, cut: st.cut, capped: st.capped ? LOOSE_CAP : 0, handoff: handoff() }; },
        state,
        info(i) {
          const el = at(i); if (!el) return null;
          const form = el.form || el.closest('form'), tag = el.tagName.toLowerCase(), ty = (el.getAttribute('type') || '').toLowerCase();
          return { label: nameOf(el), text: clean(el.value && ['button', 'submit', 'reset'].includes(ty) ? el.value : visibleName(el), 80), tag, type: ty, href: el.href ? safeURL(el.href) : '', host: location.host,
            submit: !!form && ((tag === 'button' && (ty === '' || ty === 'submit')) || (tag === 'input' && (ty === 'submit' || ty === 'image'))),
            secret: secret(el), formPassword: !!form && !!form.querySelector('input[type=password]'), handoff: handoff(),
            formSubmits: form ? [...form.querySelectorAll('button, input[type=submit], input[type=image]')].filter(b => { const t = (b.getAttribute('type') || '').toLowerCase(); return b.tagName !== 'BUTTON' || t === '' || t === 'submit'; }).slice(0, 6).map(b => nameOf(b) + ' ' + visibleName(b)).join(' | ') : '' };
        },
        point(i) {
          const el = at(i); if (!el) return null;
          el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          const r = el.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2, hit = document.elementFromPoint(x, y);
          return { x, y, hit: !!hit && (hit === el || el.contains(hit) || hit.contains(el)) };
        },
        press(i) { const el = at(i); if (!el) return false; el.click(); return true; },
        focus(i) {
          const el = at(i); if (!el) return false;
          el.focus();
          if (document.activeElement !== el || secret(el)) return false;
          if (el.isContentEditable) getSelection().selectAllChildren(el); else try { el.select(); } catch (e) {}
          return true;
        },
        choose(i, wanted) {
          const el = at(i); if (!el || el.tagName !== 'SELECT') return null;
          const w = wanted.trim().toLowerCase(), opts = [...el.options];
          const pick = opts.find(o => o.value === wanted) || opts.find(o => o.text.trim().toLowerCase() === w) || opts.find(o => o.text.toLowerCase().includes(w));
          if (!pick) return '';
          el.value = pick.value;
          el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true }));
          return clean(pick.text, 60);
        },
        scroll(d) {
          const height = document.documentElement.scrollHeight;
          if (d === 'top') scrollTo(0, 0); else if (d === 'bottom') scrollTo(0, height); else scrollBy(0, (d === 'up' ? -0.8 : 0.8) * innerHeight);
          return Math.round(scrollY) + ' of ' + height;
        },
        hasText(t) { return !!document.body && document.body.innerText.toLowerCase().includes(t.toLowerCase()); }
      };
    })()
    """
}

extension BrowserScript {
    /// What only Rick's own window uses. Kept out of `library` because the extension carries a copy of that. Finds elements by their stamped ref, so it needs nothing private to `library`.
    package static let ownWindow = """
    (() => {
      const at = i => { const el = document.querySelector('[data-rick-ref="' + i + '"]'); return el && el.isConnected ? el : null; };
      return {
        spot(i, still) {
          const el = at(i); if (!el) return null;
          if (!still) el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          const r = el.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2, hit = document.elementFromPoint(x, y);
          return { x, y, hit: !!hit && (hit === el || el.contains(hit) || hit.contains(el)) };
        },
        fileInput(i) { const el = at(i); return el && el.tagName === 'INPUT' && el.type === 'file' ? el : null; }
      };
    })()
    """
}
