extension HeadlessSession {
    static let snapshot = #"""
    const controls = Array.from(document.querySelectorAll('a[href],button,input,textarea,select,[role=button]'))
      .filter(e => e.getClientRects().length).slice(0, 300).map(e => {
        const parts = [];
        for (let node = e; node; node = node.parentElement) {
          const index = node.parentElement ? Array.prototype.indexOf.call(node.parentElement.children, node)+1 : 1;
          parts.unshift(node.localName + ':nth-child(' + index + ')');
        }
        return {selector: parts.join('>'), type: e.type || e.localName,
          label: (e.getAttribute('aria-label') || e.labels?.[0]?.innerText || e.placeholder || e.innerText || '').slice(0, 200)};
      });
    return {url: location.href, title: document.title, text: (document.body?.innerText || '').slice(0, 50000), controls};
    """#

    static let action = #"""
    const nodes = document.querySelectorAll(selector);
    if (!nodes.length) return 'No matching element.';
    if (op === 'wait') return 'done';
    if (nodes.length !== 1) return 'Ambiguous selector.';
    const e = nodes[0];
    if (e.matches(':disabled')) return 'Disabled control.';
    if (op === 'click') e.click();
    else {
      if (!e.matches('input:not([type=file]),textarea,select') || e.readOnly) return 'Not editable.';
      e.value = value;
      for (const type of ['input','change']) e.dispatchEvent(new Event(type, {bubbles:true}));
    }
    return 'done';
    """#

    static let loginForm = #"""
    if (location.origin !== origin) return false;
    const fields = Array.from(document.querySelectorAll('input[type=password]'))
      .filter(e => e.getClientRects().length && !e.disabled && !e.readOnly && e.autocomplete !== 'new-password');
    if (fields.length !== 1) return false;
    const field = fields[0], form = field.form;
    if (form && new URL(form.action, location.href).origin !== origin) return false;
    const user = (form || document).querySelector('input[autocomplete=username],input[type=email],input[type=text],input:not([type])');
    function fill(input, value) {
      input.value = value;
      for (const type of ['input','change']) input.dispatchEvent(new Event(type, {bubbles:true}));
    }
    if (user && !user.disabled && !user.readOnly) fill(user, username);
    if (!field.isConnected || field.type !== 'password' || location.origin !== origin ||
        field.form !== form || (form && new URL(form.action, location.href).origin !== origin)) return false;
    fill(field, password);
    return true;
    """#
}
