extension HeadlessSession {
    /// Captures console messages and uncaught errors in a tiny capped ring buffer
    /// in the page world with zero per-call IPC overhead; read on demand by `console`.
    static let consoleCapture = #"""
    (() => {
      if (window.__barcConsoleInstalled) return;
      Object.defineProperty(window, '__barcConsoleInstalled', { value: true, enumerable: false });
      const buf = [];
      const MAX = 100;
      const push = (level, args) => {
        const text = args.map(a => {
          if (typeof a === 'string') return a;
          if (a instanceof Error) return a.stack || a.message;
          try { return JSON.stringify(a); } catch { return String(a); }
        }).join(' ').slice(0, 1000);
        buf.push({ level, text, t: Date.now() });
        if (buf.length > MAX) buf.shift();
      };
      for (const level of ['log', 'info', 'warn', 'error']) {
        const orig = console[level];
        if (typeof orig === 'function') {
          console[level] = function(...args) {
            push(level, args);
            return orig.apply(this, args);
          };
        }
      }
      window.addEventListener('error', e => push('exception', [e.message || 'Uncaught error', e.filename ? `${e.filename}:${e.lineno}` : '']));
      window.addEventListener('unhandledrejection', e => push('rejection', [e.reason]));
      Object.defineProperty(window, '__barcConsoleRead', {
        enumerable: false,
        value: (clear) => {
          const out = buf.slice();
          if (clear) buf.length = 0;
          return out;
        }
      });
    })();
    """#

    /// Fast, token-efficient DOM snapshot with short `@eN` element refs, open
    /// Shadow DOM support, rich interactive roles, and zero password leakage.
    static let snapshot = #"""
    const _limit = (typeof maxControls === 'number' && maxControls > 0) ? Math.min(maxControls, 500) : 200;
    const _maxText = (typeof maxText === 'number' && maxText >= 0) ? Math.min(maxText, 100000) : 20000;
    const _includeText = (typeof includeText === 'boolean') ? includeText : true;
    const _compact = (typeof compact === 'boolean') ? compact : false;
    const _scope = (typeof scope === 'string' && scope.length) ? document.querySelector(scope) : document;
    if (!_scope) return { error: 'Scope selector matched no element.' };

    const INTERACTIVE = 'a[href],button,input,textarea,select,summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=radio],[role=switch],[role=combobox],[role=textbox],[contenteditable=true],[contenteditable=""]';

    const refs = new Map();
    globalThis.__barcRefs = refs;
    let refCounter = 0;

    function shortSelector(el) {
      if (el.id && /^[A-Za-z_][\w-]*$/.test(el.id) && document.getElementById(el.id) === el) {
        return '#' + CSS.escape(el.id);
      }
      const tid = el.getAttribute('data-testid');
      if (tid) return '[data-testid="' + tid.replace(/"/g, '\\"') + '"]';
      const name = el.getAttribute('name');
      if (name && /^(input|textarea|select|button)$/i.test(el.localName)) {
        return el.localName + '[name="' + name.replace(/"/g, '\\"') + '"]';
      }
      const parts = [];
      for (let node = el, depth = 0; node && node.nodeType === 1 && depth < 4; node = node.parentElement, depth++) {
        if (node.id && /^[A-Za-z_][\w-]*$/.test(node.id) && document.getElementById(node.id) === node) {
          parts.unshift('#' + CSS.escape(node.id));
          break;
        }
        const parent = node.parentElement;
        if (!parent) { parts.unshift(node.localName); break; }
        let idx = 1;
        for (let sib = node.previousElementSibling; sib; sib = sib.previousElementSibling) {
          if (sib.localName === node.localName) idx++;
        }
        parts.unshift(node.localName + ':nth-of-type(' + idx + ')');
      }
      return parts.join('>');
    }

    const controls = [];
    const lines = [];

    function collect(root) {
      const candidates = root.querySelectorAll(INTERACTIVE);
      for (let i = 0; i < candidates.length && refCounter < _limit; i++) {
        const e = candidates[i];
        if (e.getAttribute('aria-hidden') === 'true') continue;
        if (e.localName === 'input' && e.type === 'hidden') continue;
        if (!e.getClientRects().length) continue;

        const ref = '@e' + (++refCounter);
        refs.set(ref, e);

        const role = e.getAttribute('role') || (e.localName === 'a' ? 'link' : (e.localName === 'input' ? (e.type || 'text') : e.localName));
        const rawLabel = e.getAttribute('aria-label') || e.labels?.[0]?.innerText || e.placeholder || e.innerText || e.getAttribute('title') || e.getAttribute('name') || '';
        const label = rawLabel.replace(/\s+/g, ' ').trim().slice(0, 160);

        const item = { ref, type: role, label };
        if (e.localName === 'a' && e.href) item.href = e.getAttribute('href').slice(0, 240);
        if (e.disabled || e.getAttribute('aria-disabled') === 'true') item.disabled = true;
        if ((e.localName === 'input' && (e.type === 'checkbox' || e.type === 'radio')) || e.hasAttribute('aria-checked')) {
          item.checked = Boolean(e.checked || e.getAttribute('aria-checked') === 'true');
        } else if (e.localName === 'input' && e.type !== 'password' && e.type !== 'file' && e.value) {
          item.value = String(e.value).slice(0, 120);
        } else if (e.localName === 'textarea' && e.value) {
          item.value = String(e.value).slice(0, 120);
        } else if (e.localName === 'select' && e.selectedOptions?.length) {
          item.value = (e.selectedOptions[0].textContent || e.value || '').trim().slice(0, 120);
        }
        if (!_compact) {
          item.selector = shortSelector(e);
          controls.push(item);
        } else {
          let line = `${ref} [${role}]`;
          if (label) line += ` "${label}"`;
          if (item.value !== undefined) line += ` val="${item.value}"`;
          if (item.checked !== undefined) line += item.checked ? ' [checked]' : ' [unchecked]';
          if (item.disabled) line += ' [disabled]';
          if (item.href) line += ` -> ${item.href}`;
          lines.push(line);
        }
      }
      if (refCounter < _limit) {
        const all = root.querySelectorAll('*');
        for (let i = 0; i < all.length && refCounter < _limit; i++) {
          if (all[i].shadowRoot) collect(all[i].shadowRoot);
        }
      }
    }

    collect(_scope);

    const result = {
      url: location.href,
      title: document.title,
      refCount: refCounter
    };
    if (_compact) {
      result.summary = lines.join('\n');
    } else {
      result.controls = controls;
    }
    if (_includeText) {
      const textRoot = (_scope === document ? document.body : _scope);
      const rawText = (textRoot?.innerText || '').replace(/\n{3,}/g, '\n\n').trim();
      result.text = rawText.slice(0, _maxText);
      if (rawText.length > _maxText) result.textTruncated = true;
    }
    return result;
    """#

    /// Resolves `@eN` refs or CSS selectors (including open shadow roots) and
    /// performs `click`, `fill`, `select`, `hover`, `focus`, or `wait` with
    /// framework-safe (React/Vue/Angular) value setters.
    static let action = #"""
    function resolveAll(sel) {
      if (typeof sel === 'string' && /^@e\d+$/.test(sel)) {
        const el = globalThis.__barcRefs?.get(sel);
        if (!el) return { error: 'Unknown element ref ' + sel + '. Run snapshot first.' };
        if (!el.isConnected) return { error: 'Stale element ref ' + sel + '. Run snapshot again.' };
        return { nodes: [el] };
      }
      let nodes = Array.from(document.querySelectorAll(sel));
      if (!nodes.length) {
        const stack = [document];
        while (stack.length && !nodes.length) {
          const root = stack.pop();
          for (const el of root.querySelectorAll('*')) {
            if (el.shadowRoot) {
              const found = el.shadowRoot.querySelectorAll(sel);
              if (found.length) { nodes = Array.from(found); break; }
              stack.push(el.shadowRoot);
            }
          }
        }
      }
      return { nodes };
    }

    function setNativeValue(el, val) {
      const proto = el.localName === 'textarea'
        ? HTMLTextAreaElement.prototype
        : el.localName === 'select'
          ? HTMLSelectElement.prototype
          : HTMLInputElement.prototype;
      const desc = Object.getOwnPropertyDescriptor(proto, 'value');
      if (desc && typeof desc.set === 'function') desc.set.call(el, val);
      else el.value = val;
    }

    const target = (typeof ref === 'string' && ref.length) ? ref : selector;
    const resolved = resolveAll(target);
    if (resolved.error) return resolved.error;
    const nodes = resolved.nodes;
    if (!nodes.length) return 'No matching element.';
    if (op === 'wait') return 'done';
    if (nodes.length !== 1) return 'Ambiguous selector (' + nodes.length + ' matches). Use a @ref from snapshot or a more specific selector.';
    const e = nodes[0];
    if (e.matches(':disabled') || e.getAttribute('aria-disabled') === 'true') return 'Disabled control.';

    if (typeof e.scrollIntoView === 'function') {
      e.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
    }

    if (op === 'hover') {
      const r = e.getBoundingClientRect();
      const opts = { bubbles: true, cancelable: true, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 };
      e.dispatchEvent(new PointerEvent('pointerover', opts));
      e.dispatchEvent(new PointerEvent('pointerenter', { ...opts, bubbles: false }));
      e.dispatchEvent(new MouseEvent('mouseover', opts));
      e.dispatchEvent(new MouseEvent('mouseenter', { ...opts, bubbles: false }));
      return 'done';
    }

    if (op === 'focus') {
      if (typeof e.focus === 'function') e.focus();
      return 'done';
    }

    if (op === 'click') {
      const r = e.getBoundingClientRect();
      const opts = { bubbles: true, cancelable: true, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, button: 0 };
      if (typeof e.focus === 'function') e.focus();
      e.dispatchEvent(new PointerEvent('pointerdown', opts));
      e.dispatchEvent(new MouseEvent('mousedown', opts));
      e.dispatchEvent(new PointerEvent('pointerup', opts));
      e.dispatchEvent(new MouseEvent('mouseup', opts));
      e.click();
      return 'done';
    }

    if (op === 'select') {
      if (e.localName !== 'select') return 'Target is not a <select> element.';
      const wanted = String(value);
      const opt = Array.from(e.options).find(o => o.value === wanted)
        || Array.from(e.options).find(o => o.textContent.trim().toLowerCase() === wanted.trim().toLowerCase());
      if (!opt) return 'No matching option "' + wanted + '".';
      setNativeValue(e, opt.value);
      for (const type of ['input', 'change']) e.dispatchEvent(new Event(type, { bubbles: true }));
      return 'done';
    }

    // fill
    if (e.localName === 'input' && (e.type === 'checkbox' || e.type === 'radio')) {
      const truthy = ['true', '1', 'yes', 'on', 'checked'].includes(String(value).toLowerCase());
      if (e.checked !== truthy) e.click();
      return 'done';
    }
    if (e.isContentEditable) {
      if (typeof e.focus === 'function') e.focus();
      e.innerText = value;
      for (const type of ['input', 'change']) e.dispatchEvent(new Event(type, { bubbles: true }));
      return 'done';
    }
    if (!e.matches('input:not([type=file]),textarea,select') || e.readOnly) return 'Not editable.';
    if (typeof e.focus === 'function') e.focus();
    if (e.localName === 'select') {
      const opt = Array.from(e.options).find(o => o.value === value)
        || Array.from(e.options).find(o => o.textContent.trim().toLowerCase() === String(value).trim().toLowerCase());
      setNativeValue(e, opt ? opt.value : value);
    } else {
      setNativeValue(e, value);
    }
    e.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: String(value) }));
    e.dispatchEvent(new Event('change', { bubbles: true }));
    if (typeof submit === 'boolean' && submit) {
      e.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true, cancelable: true }));
      e.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
      if (e.form) {
        if (typeof e.form.requestSubmit === 'function') e.form.requestSubmit();
        else e.form.submit();
      }
    }
    return 'done';
    """#

    /// Event-driven wait using `MutationObserver` (zero IPC polling overhead,
    /// resolves on the exact frame the DOM condition becomes true).
    static let waitScript = #"""
    return await new Promise((resolve) => {
      function check() {
        if (urlContains && !location.href.includes(urlContains)) return false;
        if (text) {
          const bodyText = document.body?.innerText || '';
          const has = bodyText.includes(text);
          if (hidden ? has : !has) return false;
        }
        if (target) {
          let el = null;
          if (/^@e\d+$/.test(target)) {
            const candidate = globalThis.__barcRefs?.get(target);
            el = (candidate && candidate.isConnected) ? candidate : null;
          } else {
            el = document.querySelector(target);
          }
          const visible = Boolean(el && el.getClientRects().length > 0);
          if (hidden ? visible : !el) return false;
        }
        return true;
      }

      if (check()) { resolve('done'); return; }

      let done = false;
      const finish = (status) => {
        if (done) return;
        done = true;
        observer.disconnect();
        if (urlTimer) clearInterval(urlTimer);
        clearTimeout(deadlineTimer);
        resolve(status);
      };

      const observer = new MutationObserver(() => { if (check()) finish('done'); });
      observer.observe(document.documentElement || document, {
        childList: true, subtree: true, attributes: true, characterData: true
      });
      const urlTimer = urlContains ? setInterval(() => { if (check()) finish('done'); }, 50) : null;
      const deadlineTimer = setTimeout(() => finish('Timed out waiting for condition.'), timeoutMs);
    });
    """#

    static let pressScript = #"""
    let target = document.activeElement || document.body;
    if (refOrSelector) {
      if (/^@e\d+$/.test(refOrSelector)) {
        const el = globalThis.__barcRefs?.get(refOrSelector);
        if (!el || !el.isConnected) return 'Stale or unknown ref ' + refOrSelector;
        target = el;
      } else {
        const el = document.querySelector(refOrSelector);
        if (!el) return 'No matching element.';
        target = el;
      }
      if (typeof target.focus === 'function') target.focus();
    }
    const opts = { key, code: key.length === 1 ? 'Key' + key.toUpperCase() : key, bubbles: true, cancelable: true };
    const notCanceled = target.dispatchEvent(new KeyboardEvent('keydown', opts));
    target.dispatchEvent(new KeyboardEvent('keypress', opts));
    target.dispatchEvent(new KeyboardEvent('keyup', opts));
    if (notCanceled && key === 'Enter' && target.form) {
      if (typeof target.form.requestSubmit === 'function') target.form.requestSubmit();
      else target.form.submit();
    }
    return 'done';
    """#

    static let scrollScript = #"""
    if (refOrSelector) {
      const el = /^@e\d+$/.test(refOrSelector)
        ? globalThis.__barcRefs?.get(refOrSelector)
        : document.querySelector(refOrSelector);
      if (!el || !el.isConnected) return { error: 'No matching element to scroll to.' };
      el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
    } else if (direction) {
      const delta = (typeof amount === 'number' && amount > 0) ? amount : Math.round(window.innerHeight * 0.85);
      if (direction === 'top') window.scrollTo(0, 0);
      else if (direction === 'bottom') window.scrollTo(0, document.documentElement.scrollHeight);
      else if (direction === 'up') window.scrollBy(0, -delta);
      else window.scrollBy(0, delta);
    } else {
      window.scrollTo(typeof x === 'number' ? x : window.scrollX, typeof y === 'number' ? y : window.scrollY);
    }
    return {
      x: Math.round(window.scrollX),
      y: Math.round(window.scrollY),
      maxY: Math.max(0, document.documentElement.scrollHeight - window.innerHeight)
    };
    """#

    /// Fast targeted extraction (`text`, `html`, `markdown`, `links`) without
    /// running full control-ref indexing.
    static let extractScript = #"""
    const root = (typeof scope === 'string' && scope.length) ? document.querySelector(scope) : (document.body || document.documentElement);
    if (!root) return { error: 'Scope selector matched no element.' };
    const cap = (typeof maxLength === 'number' && maxLength > 0) ? Math.min(maxLength, 200000) : 50000;

    if (mode === 'text') {
      const raw = (root.innerText || '').replace(/\n{3,}/g, '\n\n').trim();
      return { url: location.href, title: document.title, text: raw.slice(0, cap), truncated: raw.length > cap };
    }
    if (mode === 'html') {
      const raw = root.outerHTML || '';
      return { url: location.href, title: document.title, html: raw.slice(0, cap), truncated: raw.length > cap };
    }
    if (mode === 'links') {
      const seen = new Set();
      const links = [];
      for (const a of root.querySelectorAll('a[href]')) {
        const href = a.href;
        if (!href || !/^https?:/i.test(href) || seen.has(href)) continue;
        seen.add(href);
        links.push({ text: (a.innerText || a.getAttribute('aria-label') || '').replace(/\s+/g, ' ').trim().slice(0, 140), href });
        if (links.length >= 300) break;
      }
      return { url: location.href, title: document.title, links };
    }
    // Lightweight structured markdown for LLM ingestion
    function toMd(node) {
      if (!node) return '';
      if (node.nodeType === 3) return node.nodeValue.replace(/\s+/g, ' ');
      if (node.nodeType !== 1) return '';
      const tag = node.localName;
      if (/^(script|style|noscript|svg|template|nav|footer)$/.test(tag)) return '';
      if (node.hidden || node.getAttribute('aria-hidden') === 'true') return '';
      const inner = Array.from(node.childNodes).map(toMd).join('');
      const trimmed = inner.trim();
      if (!trimmed && tag !== 'br' && tag !== 'hr') return '';
      if (/^h[1-6]$/.test(tag)) return `\n\n${'#'.repeat(Number(tag[1]))} ${trimmed}\n\n`;
      if (tag === 'p' || tag === 'section' || tag === 'article' || tag === 'div') return `\n${trimmed}\n`;
      if (tag === 'li') return `\n- ${trimmed}`;
      if (tag === 'pre') return `\n\`\`\`\n${node.innerText || trimmed}\n\`\`\`\n`;
      if (tag === 'code') return `\`${trimmed}\``;
      if (tag === 'a' && node.href) return `[${trimmed}](${node.href})`;
      if (tag === 'br') return '\n';
      if (tag === 'hr') return '\n---\n';
      return inner;
    }
    const raw = toMd(root).replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
    return { url: location.href, title: document.title, markdown: raw.slice(0, cap), truncated: raw.length > cap };
    """#

    static let loginForm = #"""
    if (location.origin !== origin) return false;
    const fields = Array.from(document.querySelectorAll('input[type=password]'))
      .filter(e => e.getClientRects().length && !e.disabled && !e.readOnly && e.autocomplete !== 'new-password');
    if (fields.length !== 1) return false;
    const field = fields[0], form = field.form;
    if (form && new URL(form.action, location.href).origin !== origin) return false;
    const user = (form || document).querySelector('input[autocomplete=username],input[type=email],input[type=text],input:not([type])');
    const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')?.set;
    function fill(input, value) {
      if (setter) setter.call(input, value);
      else input.value = value;
      for (const type of ['input','change']) input.dispatchEvent(new Event(type, {bubbles:true}));
    }
    if (user && !user.disabled && !user.readOnly) fill(user, username);
    if (!field.isConnected || field.type !== 'password' || location.origin !== origin ||
        field.form !== form || (form && new URL(form.action, location.href).origin !== origin)) return false;
    fill(field, password);
    return true;
    """#
}
