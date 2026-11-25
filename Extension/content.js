// Mirrors BrowserScript.library in BrowserPage.swift, which a test keeps in step. Injected on demand by background.js, in the extension's isolated world.
if (!globalThis.__rick) {
  const lib = (() => {
    const known = new Map();
    let next = 1;
    const SKIP = new Set(['SCRIPT','STYLE','NOSCRIPT','TEMPLATE','SVG','HEAD','IFRAME','CANVAS','VIDEO','AUDIO','OBJECT','EMBED','OPTION']);
    const TEXTUAL = new Set(['P','LI','TD','TH','DD','DT','BLOCKQUOTE','PRE','FIGCAPTION','SUMMARY','LABEL','CAPTION','H1','H2','H3','H4','H5','H6']);
    const ROLES = /^(button|link|tab|menuitem|menuitemcheckbox|menuitemradio|checkbox|radio|switch|combobox|textbox|searchbox)$/;
    const INTERACTIVE = 'a[href],button,input:not([type=hidden]),select,textarea,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=radio],[role=switch],[role=combobox],[role=textbox],[contenteditable=""],[contenteditable=true]';
    const clean = (s, n = 200) => { s = (s || '').replace(/\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n) + '...' : s; };
    const shown = el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0 && getComputedStyle(el).visibility !== 'hidden'; };
    const safeURL = u => { try { const x = new URL(u); return x.origin + x.pathname + (x.search ? '?...' : ''); } catch (e) { return clean(u, 100); } };
    const OPAQUE = /tok|key|secret|auth|sig|sess|pass|code|sid|jwt|bearer|otp|nonce|csrf|state|hash/i;
    const linkURL = u => { try { const x = new URL(u); const q = [...x.searchParams].map(([k, v]) => k + '=' + (OPAQUE.test(k) || !/^[\w.~-]{1,24}$/.test(v) ? '...' : v)).join('&'); return x.origin + x.pathname + (q ? '?' + q : ''); } catch (e) { return clean(u, 100); } };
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
        || some('iframe', f => /stripe|adyen|braintree|paypal|checkout\.com|squareup|pay\.google|securepay/i.test(f.src))) return 'payment';
      if (some('input[type=password]')) return 'password';
      if (some('input[autocomplete*="webauthn"]')
        || some('button,a,[role=button]', e => (e.innerText || '').length < 80 && /(use|sign in with|log in with|continue with|create).{0,20}(passkey|security key)/i.test(e.innerText || ''))) return 'passkey';
      return null;
    };
    const unseen = (el, cs) => {
      if (+cs.opacity === 0) return true;
      if (cs.display === 'contents') return false;
      const r = el.getBoundingClientRect(), clipped = cs.overflowX !== 'visible' || cs.overflowY !== 'visible', placed = cs.position === 'absolute' || cs.position === 'fixed';
      return (placed && (r.right + scrollX <= 0 || r.bottom + scrollY <= 0)) || (clipped && (r.width <= 1 || r.height <= 1)) || /^inset\((50|100)%/.test(cs.clipPath);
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
  })();
  lib.type = (i, text, submit) => {
    if (!lib.focus(i)) return false;
    const el = document.activeElement;
    const done = text ? document.execCommand('insertText', false, text) : document.execCommand('delete');
    if (!done && 'value' in el) {
      Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el), 'value').set.call(el, text);
      el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true }));
    }
    if (submit) {
      if (el.form) el.form.requestSubmit();
      else for (const t of ['keydown', 'keypress', 'keyup']) el.dispatchEvent(new KeyboardEvent(t, { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
    }
    return true;
  };
  lib.call = (method, args) => lib[method](...args);
  globalThis.__rick = lib;
}
