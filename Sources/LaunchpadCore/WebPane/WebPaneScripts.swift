import Foundation

/// The JavaScript the built-in browser runs in a page to let a bot read it, click and type, without any browser-specific driver.
///
/// Run each with `callAsyncJavaScript(_, arguments:, in: nil, in: .page)`: the *page* content world, not the default isolated one, so
/// the scripts see the page's own elements (a script in an isolated world can read the DOM but not the page's own objects, and some
/// frameworks only react to events from the page world). Each returns a plain string, so there is nothing else to decode.
public enum WebPaneScripts {
    /// A page read lists at most this many controls unless the bot asks for more (`max_refs`; 0 = all). A front page can have hundreds of
    /// links, and every one costs the bot tokens on every turn it stays in the conversation.
    public static let defaultMaxRefs = 80
    public static func effectiveMaxRefs(_ asked: Int) -> Int { asked < 0 ? defaultMaxRefs : asked }

    /// Reads the page: visible text in order, with `[eN]` refs on the things a bot can act on. Refs are remembered in the page
    /// (`window.__lpRefs`) until the next read or a navigation; a stale ref is reported, never guessed.
    public static let read = #"""
    const MAX = 12000, SKIP = new Set(['SCRIPT','STYLE','NOSCRIPT','TEMPLATE','SVG','HEAD','META','LINK']);
    const ACT = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=menuitem],[role=switch],[role=combobox],[contenteditable=""],[contenteditable="true"]';
    const refs = new Map(); let n = 0, size = 0, truncated = false, refsCut = false; const out = [];
    // `selector` (read only that part) and `maxRefs` (list at most that many controls; 0 = no limit) are passed in by the app.
    const root = selector ? document.querySelector(selector) : (document.body || document.documentElement);
    if (!root) return 'ERR selector: nothing on the page matches "' + selector + '".';
    const squash = s => (s || '').replace(/\s+/g, ' ').trim();
    const visible = el => {
      const st = getComputedStyle(el);
      if (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0') return false;
      const r = el.getBoundingClientRect(); return r.width > 0 || r.height > 0;
    };
    const kind = el => {
      const t = el.tagName.toLowerCase(), role = el.getAttribute('role');
      if (t === 'a') return 'link'; if (t === 'button' || role === 'button') return 'button';
      if (t === 'select' || role === 'combobox') return 'select'; if (t === 'textarea') return 'textbox';
      if (t === 'input') { const ty = (el.type || 'text').toLowerCase();
        if (ty === 'checkbox' || ty === 'radio') return ty; if (ty === 'submit' || ty === 'button') return 'button'; return 'textbox:' + ty; }
      return role || (el.isContentEditable ? 'textbox' : t);
    };
    const label = el => squash(el.getAttribute('aria-label') || (el.labels && el.labels[0] && el.labels[0].innerText) || el.innerText
      || el.placeholder || el.title || el.alt || el.getAttribute('name') || el.value).slice(0, 90);
    const push = line => { if (size + line.length > MAX) { truncated = true; return false; } out.push(line); size += line.length + 1; return true; };
    let buf = '';   // inline text runs are joined into one line, and flushed at block edges and before a control
    const flush = () => { const t = squash(buf); buf = ''; if (t) push(t); };
    function walk(node, depth) {
      if (truncated || depth > 60) return;
      if (node.nodeType === 3) { buf += ' ' + node.nodeValue; return; }
      if (node.nodeType !== 1 || SKIP.has(node.tagName.toUpperCase())) return;
      if (!visible(node)) return;
      const block = !/^inline/.test(getComputedStyle(node).display);
      if (node.matches(ACT)) {
        if (maxRefs > 0 && n >= maxRefs) { refsCut = true; return; }
        flush();
        const id = 'e' + (++n); refs.set(id, node);
        let line = '[' + id + '] ' + kind(node) + ' "' + label(node) + '"';
        if (node.tagName === 'A' && node.href) line += ' -> ' + node.getAttribute('href').slice(0, 120);
        if ((node.value || '') !== '' && /^(INPUT|TEXTAREA|SELECT)$/.test(node.tagName) && node.type !== 'password') line += ' = "' + String(node.value).slice(0, 60) + '"';
        if (node.type === 'password') line += ' (password field)';
        if (node.checked) line += ' (checked)'; if (node.disabled) line += ' (disabled)';
        push(line); return;
      }
      if (block) flush();
      const sr = node.shadowRoot; if (sr) for (const c of sr.childNodes) walk(c, depth + 1);
      for (const c of node.childNodes) walk(c, depth + 1);
      if (block) flush();
    }
    walk(root, 0);
    flush();
    window.__lpRefs = refs;
    return 'Title: ' + squash(document.title) + '\nURL: ' + location.href + '\n\n' + out.join('\n') + (truncated ? '\n… (page cut here)' : '') + (refsCut ? '\n… (more controls not listed: raise max_refs, or use selector to read one part)' : '');
    """#

    /// Clicks the element with `ref` (arguments: `ref`). Returns what it clicked, or why it couldn't.
    public static let click = #"""
    const el = window.__lpRefs && window.__lpRefs.get(ref);
    if (!el || !el.isConnected) return 'ERR stale: that ref is gone (the page changed). Read the page again.';
    if (el.disabled) return 'ERR disabled: that control is disabled.';
    el.scrollIntoView({ block: 'center', inline: 'center' });
    el.focus && el.focus();
    el.click();
    return 'Clicked ' + ref + '.';
    """#

    /// Types into the element with `ref` (arguments: `ref`, `text`, `submit`). Sets the value the way a user's typing would, so
    /// frameworks that watch input events (React and friends) see it. `submit` presses Enter afterwards.
    public static let type = #"""
    const el = window.__lpRefs && window.__lpRefs.get(ref);
    if (!el || !el.isConnected) return 'ERR stale: that ref is gone (the page changed). Read the page again.';
    el.scrollIntoView({ block: 'center' });
    el.focus();
    if (el.isContentEditable) { el.textContent = text; el.dispatchEvent(new InputEvent('input', { bubbles: true, data: text, inputType: 'insertText' })); }
    else if (el.tagName === 'SELECT') {
      const o = Array.from(el.options).find(x => x.text.trim() === text || x.value === text);
      if (!o) return 'ERR option: no option "' + text + '". Options: ' + Array.from(el.options).map(x => x.text.trim()).slice(0, 12).join(' | ');
      el.value = o.value; el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true }));
    } else if ('value' in el) {
      const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      const set = Object.getOwnPropertyDescriptor(proto, 'value').set;
      set.call(el, text);
      el.dispatchEvent(new InputEvent('input', { bubbles: true, data: text, inputType: 'insertText' }));
      el.dispatchEvent(new Event('change', { bubbles: true }));
    } else return 'ERR not-typeable: that element takes no text.';
    if (submit) {
      const k = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true };
      el.dispatchEvent(new KeyboardEvent('keydown', k)); el.dispatchEvent(new KeyboardEvent('keypress', k));
      if (el.form && el.tagName !== 'TEXTAREA') { el.form.requestSubmit ? el.form.requestSubmit() : el.form.submit(); }
      el.dispatchEvent(new KeyboardEvent('keyup', k));
    }
    return 'Typed into ' + ref + (submit ? ' and pressed Enter.' : '.');
    """#
}
