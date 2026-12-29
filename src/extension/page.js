// Runs inside a driven page, in an isolated world the page can't touch.
// `prefix` marks an embedded frame's controls: "2." makes [2.5 button].
function mcodePage(prefix, op, target, value) {
  const INTERACTIVE = 'a[href],button,input,select,textarea,summary,[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=menuitem],[role=option],[role=switch],[role=combobox],[contenteditable=""],[contenteditable=true]';
  const BLOCK = /^(address|article|aside|blockquote|dd|div|dl|dt|fieldset|figure|footer|form|h[1-6]|header|hr|li|main|nav|ol|p|pre|section|table|tr|ul)$/;
  const refs = globalThis.mcodeRefs ??= [];
  const clean = s => (s ?? '').replace(/\s+/g, ' ').trim();
  const visible = el => el.checkVisibility({ visibilityProperty: true, opacityProperty: true });

  function name(el) {
    const by = el.getAttribute('aria-labelledby')?.split(/\s+/).map(id => document.getElementById(id)?.textContent).join(' ');
    const value = /^(submit|button|reset)$/.test(el.type) ? el.value : '';
    return clean(el.getAttribute('aria-label') || by || el.labels?.[0]?.innerText || value ||
      (el.matches('input,select,textarea') ? '' : el.innerText) ||
      el.placeholder || el.title || el.querySelector?.('img[alt]')?.alt || el.name).slice(0, 120);
  }
  function ref(el) {
    const at = refs.findIndex(r => r.deref() === el);
    return at >= 0 ? at + 1 : refs.push(new WeakRef(el));
  }
  function describe(el) {
    const kind = el.getAttribute('role') || { A: 'link', SELECT: 'select', TEXTAREA: 'text' }[el.tagName] ||
      (el.tagName === 'INPUT' ? el.type : el.isContentEditable ? 'text' : 'button');
    let state = '';
    if (el.type === 'password') state = el.value ? ' (filled)' : '';
    else if (el.type === 'checkbox' || el.type === 'radio') state = el.checked ? ' (checked)' : '';
    else if (el.tagName === 'SELECT') state = ` = "${clean(el.selectedOptions[0]?.text)}"`;
    else if (el.matches('input,textarea') && el.value) state = ` = "${clean(el.value).slice(0, 80)}"`;
    if (el.disabled) state += ' (disabled)';
    return `[${prefix}${ref(el)} ${kind} "${name(el)}"${state}]`;
  }

  function read() {
    let out = '';
    const line = () => { if (out && !out.endsWith('\n')) out += '\n'; };
    (function walk(node) {
      if (out.length > 40000) return;
      if (node.nodeType === Node.TEXT_NODE) {
        const s = node.data.replace(/\s+/g, ' ');
        if (s !== ' ' || !/\s$/.test(out)) out += s;
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE) return;
      if (/^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE|svg)$/.test(node.tagName)) return;
      if (getComputedStyle(node).display !== 'contents' && !visible(node)) return;
      if (node.tagName === 'BR') return line();
      if (node.tagName === 'IFRAME') { line(); out += `[embedded frame ${JSON.stringify(clean(node.title || node.name))}]\n`; return; }
      if (node.matches(INTERACTIVE)) { out += (/\s$/.test(out) || !out ? '' : ' ') + describe(node) + ' '; return; }
      const tag = node.tagName.toLowerCase(), block = BLOCK.test(tag);
      if (block) line();
      if (/^h[1-6]$/.test(tag)) out += '#'.repeat(Number(tag[1])) + ' ';
      if (tag === 'li') out += '- ';
      for (const child of (node.shadowRoot ?? node).childNodes) walk(child);
      if (tag === 'slot') node.assignedNodes().forEach(walk);
      if (block) line(); else if (tag === 'td' || tag === 'th') out += ' | ';
    })(document.body ?? document.documentElement);
    const text = out.split('\n').map(s => s.trim()).filter(Boolean).join('\n');
    return `${document.title}\n${location.href}\n\n${text}${out.length > 40000 ? '\n[the page continues; it was cut here]' : ''}`;
  }

  function find() {
    const el = refs[target - 1]?.deref();
    if (!el?.isConnected) throw `element ${prefix}${target} is gone; read the page again`;
    return el;
  }
  function match() {
    const all = [];
    (function collect(root) {
      for (const el of root.querySelectorAll('*')) {
        if (el.matches(INTERACTIVE) && visible(el)) all.push(el);
        if (el.shadowRoot) collect(el.shadowRoot);
      }
    })(document);
    const want = clean(target).toLowerCase();
    return all.filter(el => name(el).toLowerCase().includes(want))
      .map(el => ({ ref: ref(el), label: describe(el), exact: name(el).toLowerCase() === want }));
  }

  try {
    if (op === 'read') return { value: read() };
    if (op === 'has') return { value: (document.body?.innerText ?? '').includes(target) };
    if (op === 'match') return { value: match() };
    if (op === 'covered') {
      const hit = document.elementFromPoint(target, value);
      return { value: hit?.tagName === 'IFRAME' || hit?.shadowRoot ? '' : `<${hit?.tagName.toLowerCase() ?? 'nothing'}> "${clean(hit?.innerText).slice(0, 60)}"` };
    }
    const el = find();
    if (el.disabled) throw `${describe(el)} is disabled`;
    if (op === 'type') {
      if (el.tagName === 'SELECT') {
        const option = [...el.options].find(o => clean(o.text) === clean(value) || o.value === value);
        if (!option) throw `no option "${value}"; choose from: ${[...el.options].map(o => clean(o.text)).join(', ')}`;
        el.value = option.value;
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return { value: { done: describe(el) } };
      }
      if (!el.isContentEditable && !el.matches('input,textarea')) throw `${describe(el)} doesn't take text`;
      el.scrollIntoView({ block: 'center', behavior: 'instant' });
      el.focus();
      if (el.select) el.select(); else getSelection().selectAllChildren(el);
      return { value: { label: describe(el) } };
    }
    el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    const box = [...el.getClientRects()].find(r => r.width && r.height);
    if (!box) throw `${describe(el)} has no size on screen`;
    if (!innerWidth || !innerHeight) throw 'the browser window is too small or minimized; ask the user to restore it';
    const x = box.x + box.width / 2, y = box.y + box.height / 2;
    let hit = document.elementFromPoint(x, y);
    while (hit?.shadowRoot?.elementFromPoint(x, y) && hit.shadowRoot.elementFromPoint(x, y) !== hit) hit = hit.shadowRoot.elementFromPoint(x, y);
    const label = [...(el.labels ?? [])].some(l => l.contains(hit));
    if (!hit || !(el.contains(hit) || hit.contains(el) || label)) throw `${describe(el)} is covered by <${hit?.tagName.toLowerCase() ?? 'nothing'}> "${clean(hit?.innerText).slice(0, 60)}"`;
    return { value: { x, y, label: describe(el) } };
  } catch (e) {
    return { error: String(e?.message ?? e) };
  }
}
