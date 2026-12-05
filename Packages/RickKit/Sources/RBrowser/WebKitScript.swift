import Foundation

/// Page scripts of `WebKitBrowser`. All of them run in the isolated "rick-agent" content world, so page scripts cannot see or alter them.
enum WebKitScript {
    /// Installed in every frame at document start: `rick` is the shared snapshot library, `rickWK` the input actions below.
    static let install = "globalThis.rick = \(BrowserScript.library); globalThis.rickWK = \(actions);"

    /// Lets the host learn the frame handle of each subframe, which `callAsyncJavaScript` needs to run inside it, cross-origin ones included.
    static let hello = "if (window !== window.top) webkit.messageHandlers.rickFrame.postMessage(1);"

    /// The body of a `callAsyncJavaScript` call that returns `expression` as JSON text.
    static func call(_ expression: String) -> String { "return JSON.stringify(\(expression)) ?? 'null';" }

    /// Synthetic input. WKWebView has no way to inject native events, so these are dispatched on the element; pages see `isTrusted` false.
    /// Elements are found by the `data-rick-ref` stamp the snapshot library leaves, through open shadow roots.
    static let actions = """
    (() => {
      const at = n => {
        const selector = '[data-rick-ref="' + n + '"]';
        const find = root => {
          const hit = root.querySelector(selector);
          if (hit) return hit;
          for (const host of root.querySelectorAll('*')) if (host.shadowRoot) { const inner = find(host.shadowRoot); if (inner) return inner; }
          return null;
        };
        const el = find(document);
        return el && el.isConnected ? el : null;
      };
      const spot = (el, still) => {
        if (!still) el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        const r = el.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2;
        const root = el.getRootNode(), top = (root.elementFromPoint ? root : document).elementFromPoint(x, y);
        return { x, y, hit: !!top && (top === el || el.contains(top) || top.contains(el)) };
      };
      const base = (x, y, o) => ({ bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y, button: o.button || 0, buttons: o.buttons || 0, detail: o.detail || 0 });
      const mouse = (el, type, x, y, o = {}) => el.dispatchEvent(new MouseEvent(type, base(x, y, o)));
      const pointer = (el, type, x, y, o = {}) => el.dispatchEvent(new PointerEvent(type, { ...base(x, y, o), pointerId: 1, pointerType: 'mouse', isPrimary: true }));
      const move = (el, x, y) => {
        for (const t of ['pointerover', 'pointerenter']) pointer(el, t, x, y);
        for (const t of ['mouseover', 'mouseenter']) mouse(el, t, x, y);
        pointer(el, 'pointermove', x, y); mouse(el, 'mousemove', x, y);
      };
      const down = (el, x, y, button, detail) => {
        const buttons = button === 2 ? 2 : 1;
        pointer(el, 'pointerdown', x, y, { button, buttons }); mouse(el, 'mousedown', x, y, { button, buttons, detail });
        if (el.focus) el.focus({ preventScroll: true });
      };
      const up = (el, x, y, button, detail) => { pointer(el, 'pointerup', x, y, { button }); mouse(el, 'mouseup', x, y, { button, detail }); };
      const KEYS = { Enter: 13, Tab: 9, Escape: 27, Backspace: 8, Delete: 46, ArrowLeft: 37, ArrowUp: 38, ArrowRight: 39, ArrowDown: 40, ' ': 32 };
      const key = (el, name) => {
        const code = KEYS[name] || name.toUpperCase().charCodeAt(0);
        const init = { key: name, code: name.length === 1 ? 'Key' + name.toUpperCase() : name, keyCode: code, which: code, bubbles: true, cancelable: true, composed: true };
        const go = el.dispatchEvent(new KeyboardEvent('keydown', init));
        if (go && (name.length === 1 || name === 'Enter')) el.dispatchEvent(new KeyboardEvent('keypress', init));
        el.dispatchEvent(new KeyboardEvent('keyup', init));
        return go;
      };
      const submit = el => { if (el.tagName === 'INPUT' && el.form && el.form.requestSubmit) el.form.requestSubmit(); };
      // A synthetic key event never edits a field, so the person's typing from a picture of the page is written into the focused field here.
      const edit = (el, text, back) => {
        if (el.isContentEditable) { for (let i = 0; i < back; i++) document.execCommand('delete'); if (text) document.execCommand('insertText', false, text); return true; }
        if (el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA') return false;
        if (el.selectionStart === null) {
          const set = Object.getOwnPropertyDescriptor(el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype, 'value').set;
          set.call(el, (back ? el.value.slice(0, -back) : el.value) + text);
        } else {
          const end = el.selectionEnd, start = el.selectionStart === end ? Math.max(0, end - back) : el.selectionStart;
          el.setRangeText(text, start, end, 'end');
        }
        el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: text ? 'insertText' : 'deleteContentBackward', data: text || null }));
        return true;
      };
      return {
        click(n, kind) {
          const el = at(n); if (!el) return null;
          const p = spot(el);
          if (!p.hit) { if (kind !== 'left') return { ...p, covered: true }; el.click(); return p; }
          move(el, p.x, p.y);
          if (kind === 'hover') return p;
          if (kind === 'right') { down(el, p.x, p.y, 2, 1); up(el, p.x, p.y, 2, 1); mouse(el, 'contextmenu', p.x, p.y, { button: 2, buttons: 2 }); return p; }
          for (let count = 1; count <= (kind === 'double' ? 2 : 1); count++) { down(el, p.x, p.y, 0, count); up(el, p.x, p.y, 0, count); mouse(el, 'click', p.x, p.y, { detail: count }); }
          if (kind === 'double') mouse(el, 'dblclick', p.x, p.y, { detail: 2 });
          return p;
        },
        fill(n, text, enter) {
          const el = at(n); if (!el) return false;
          el.focus();
          if (el.isContentEditable) { getSelection().selectAllChildren(el); if (!document.execCommand('insertText', false, text)) el.textContent = text; }
          else {
            const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
            Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, text);
            el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: text }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
          }
          if (enter && key(el, 'Enter')) submit(el);
          return true;
        },
        press(name) {
          const el = document.activeElement || document.body;
          if (key(el, name) && name === 'Enter') submit(el);
          return true;
        },
        drag(from, to) {
          const a = at(from), b = at(to); if (!a || !b) return null;
          const p = spot(a), q = spot(b, true);
          if (!p.hit || !q.hit) return { covered: true };
          const dt = new DataTransfer(), native = a.draggable === true || a.getAttribute('draggable') === 'true';
          const fire = (el, type, x, y) => el.dispatchEvent(new DragEvent(type, { ...base(x, y, { buttons: 1 }), dataTransfer: dt }));
          const under = (x, y) => (b.getRootNode().elementFromPoint ? b.getRootNode() : document).elementFromPoint(x, y) || b;
          move(a, p.x, p.y); down(a, p.x, p.y, 0, 1);
          if (native) fire(a, 'dragstart', p.x, p.y);
          for (let i = 1; i <= 10; i++) {
            const x = p.x + (q.x - p.x) * i / 10, y = p.y + (q.y - p.y) * i / 10, el = under(x, y);
            pointer(el, 'pointermove', x, y, { buttons: 1 }); mouse(el, 'mousemove', x, y, { buttons: 1 });
            if (native) fire(el, 'dragover', x, y);
          }
          if (native) { fire(b, 'dragenter', q.x, q.y); fire(b, 'dragover', q.x, q.y); fire(b, 'drop', q.x, q.y); fire(a, 'dragend', q.x, q.y); }
          up(b, q.x, q.y, 0, 1);
          return q;
        },
        upload(n, data, name, type) {
          const el = at(n); if (!el || el.tagName !== 'INPUT' || el.type !== 'file') return null;
          const raw = atob(data), bytes = new Uint8Array(raw.length);
          for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
          const files = new DataTransfer(); files.items.add(new File([bytes], name, { type }));
          el.files = files.files;
          el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true }));
          return true;
        },
        tapAt(x, y) {
          const px = x * innerWidth, py = y * innerHeight, el = document.elementFromPoint(px, py);
          if (!el) return false;
          move(el, px, py); down(el, px, py, 0, 1); up(el, px, py, 0, 1); mouse(el, 'click', px, py, { detail: 1 });
          return true;
        },
        scrollBy(dx, dy) { window.scrollBy(dx, dy); return true; },
        typeText(text) { return edit(document.activeElement || document.body, text, 0); },
        key(name) {
          const el = document.activeElement || document.body;
          if (name === 'Backspace' && key(el, name)) return edit(el, '', 1);
          return this.press(name);
        },
        quiet() { return document.readyState + ':' + performance.getEntriesByType('resource').length; },
        text() { return document.body ? document.body.innerText.slice(0, 200000) : ''; }
      };
    })()
    """
}
