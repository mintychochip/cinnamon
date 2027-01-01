// Runs inside a driven page, in an isolated world the page can't touch.
// `prefix` marks an embedded frame's controls: "2." makes [2.5 button].
function cinnamonPage(prefix, op, target, value) {
  const INTERACTIVE = 'a[href],button,input,select,textarea,summary,[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=menuitem],[role=option],[role=switch],[role=combobox],[contenteditable=""],[contenteditable=true]';
  const BLOCK = /^(address|article|aside|blockquote|dd|div|dl|dt|fieldset|figure|footer|form|h[1-6]|header|hr|li|main|nav|ol|p|pre|section|table|tr|ul)$/;
  const refs = globalThis.cinnamonRefs ??= [];
  const nodeRefs = globalThis.cinnamonNodeRefs ??= [];
  const prints = globalThis.cinnamonPrints ??= [];
  const clean = s => (s ?? '').replace(/\s+/g, ' ').trim();
  const visible = el => el.checkVisibility({ visibilityProperty: true, opacityProperty: true });

  function name(el) {
    const by = el.getAttribute('aria-labelledby')?.split(/\s+/).map(id => document.getElementById(id)?.textContent).join(' ');
    const value = /^(submit|button|reset)$/.test(el.type) ? el.value : '';
    return clean(el.getAttribute('aria-label') || by || el.labels?.[0]?.innerText || value ||
      (el.matches('input,select,textarea') ? '' : el.innerText) ||
      el.placeholder || el.title || el.querySelector?.('img[alt]')?.alt || el.name).slice(0, 120);
  }
  function context(el) {
    const near = el.closest?.('tr,li') || el.closest?.('form,fieldset,article,section');
    return clean(near?.innerText).slice(0, 200);
  }
  function ref(el) {
    const found = refs.findIndex(r => r.deref() === el);
    const at = found >= 0 ? found : refs.push(new WeakRef(el)) - 1;
    prints[at] = { kind: controlKind(el), name: name(el), context: context(el) };
    return at + 1;
  }
  function nodeRef(el) {
    const at = nodeRefs.findIndex(r => r.deref() === el);
    return 'r' + (at >= 0 ? at + 1 : nodeRefs.push(new WeakRef(el)));
  }
  function controlKind(el) {
    return el.getAttribute('role') || { A: 'link', SELECT: 'select', TEXTAREA: 'text' }[el.tagName] ||
      (el.tagName === 'INPUT' ? el.type : el.isContentEditable ? 'text' : el.matches(INTERACTIVE) ? 'button' : el.localName);
  }
  const SECRET_LABEL = /\b(api[-_\s]?key|secret[-_\s]?key|access[-_\s]?token|auth[-_\s]?token|bearer|secret|token|credential|private[-_\s]?key)\b/i;
  const BARE_KEY = /^[A-Za-z0-9._\-/+:=]{16,}$/;
  function looksLikeKey(raw) {
    const s = clean(raw);
    if (!s || s.includes(' ') || s.length < 16) return false;
    if (/^https?:\/\//i.test(s)) return false;
    if (/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(s)) return true;
    const classes = (/[a-z]/.test(s) ? 1 : 0) + (/[A-Z]/.test(s) ? 1 : 0) + (/\d/.test(s) ? 1 : 0);
    return classes >= 2;
  }
  function isSecretField(el) {
    if (!el || !el.matches?.('input,textarea')) return false;
    if (el.type === 'password') return true;
    if (el.readOnly && looksLikeKey(el.value)) return true;
    const hint = `${name(el)} ${el.id || ''} ${el.name || ''} ${el.placeholder || ''} ${el.getAttribute?.('data-testid') || ''}`;
    if (SECRET_LABEL.test(hint) && looksLikeKey(el.value)) return true;
    const near = el.closest?.('tr,li,label,form,fieldset,dialog')?.innerText ?? '';
    return SECRET_LABEL.test(near.slice(0, 200)) && looksLikeKey(el.value);
  }
  function redactTextNode(node, raw) {
    if (!raw || raw.length < 16) return raw;
    const parent = node.parentElement;
    const nearEl = parent?.closest?.('tr,li,p,div,code,pre,samp,kbd,td,section,dialog');
    const inCode = !!parent?.closest?.('code,pre,samp,kbd');
    const nearText = clean(nearEl?.innerText).slice(0, 300);
    const sensitive = inCode || SECRET_LABEL.test(nearText);
    if (!sensitive) return raw;
    return raw.replace(/[A-Za-z0-9._\-/+:=]{16,}/g, tok => {
      if (!BARE_KEY.test(tok) || !looksLikeKey(tok)) return tok;
      if (!inCode && !SECRET_LABEL.test(nearText)) return tok;
      return '[redacted key]';
    });
  }
  function describe(el) {
    const kind = controlKind(el);
    let state = '';
    if (el.type === 'password') state = el.value ? ' (filled)' : '';
    else if (isSecretField(el)) state = el.value ? ' (hidden key)' : '';
    else if (el.type === 'checkbox' || el.type === 'radio') state = el.checked ? ' (checked)' : '';
    else if (el.tagName === 'SELECT') state = ` = "${clean(el.selectedOptions[0]?.text)}"`;
    else if (el.matches('input,textarea') && el.value) state = ` = "${clean(el.value).slice(0, 80)}"`;
    if (el.disabled) state += ' (disabled)';
    return `[${prefix}${ref(el)} ${kind} "${name(el)}"${state}]`;
  }

  function read(only) {
    let out = '';
    const line = () => { if (out && !out.endsWith('\n')) out += '\n'; };
    (function walk(node) {
      if (out.length > 40000) return;
      if (node.nodeType === Node.TEXT_NODE) {
        const s = redactTextNode(node, node.data).replace(/\s+/g, ' ');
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
    })(only ?? document.body ?? document.documentElement);
    const text = out.split('\n').map(s => s.trim()).filter(Boolean).join('\n');
    if (only) return text;
    return `${document.title}\n${location.href}\n\n${text}${out.length > 40000 ? '\n[the page continues; it was cut here]' : ''}`;
  }

  // The page as nodes for tree.js. Regions collapse the div soup, a
  // block owns only the text directly inside it, and controls keep the
  // numbers and labels read has always given them. Visibility uses the
  // same checks as read(), so the two can't disagree about the page.
  function snapshot() {
    const REGION = /^(header|nav|main|aside|footer|form|table|ul|ol|dl|section|article|dialog|fieldset|figure|search)$/;
    const ROLES = /^(banner|navigation|main|complementary|contentinfo|form|dialog|alertdialog|table|grid|list|tablist|toolbar|search|region)$/;
    const TEXT = /^(h[1-6]|p|li|tr|blockquote|pre|dt|dd|figcaption|caption|legend)$/;
    const nodes = [];
    const pinned = el => el.tagName === 'DIALOG' || /^(alert|alertdialog|dialog|status)$/.test(el.getAttribute('role') || '') ||
      el.hasAttribute('aria-live') ||
      /(^|[-_\s])(error|alert|toast|cookie|modal|popup|banner)([-_\s]|$)/i.test(`${el.className} ${el.id}`);
    (function walk(node, parent) {
      if (nodes.length > 8000) return;
      if (node.nodeType === Node.TEXT_NODE) {
        if (parent && clean(node.data))
          parent.text = (parent.text + ' ' + clean(redactTextNode(node, node.data))).trim().slice(0, 600);
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE) return;
      if (/^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE|svg)$/.test(node.tagName)) return;
      if (getComputedStyle(node).display !== 'contents' && !visible(node)) return;
      if (node.tagName === 'BR') return;
      const tag = node.tagName.toLowerCase(), role = node.getAttribute('role') || '';
      if (node.tagName === 'IFRAME') {
        nodes.push({ id: nodeRef(node), parent: parent?.id ?? '', kind: 'block', role: 'frame',
          name: clean(node.title || node.name), text: `[embedded frame ${JSON.stringify(clean(node.title || node.name))}]`,
          label: '', pinned: false, order: nodes.length });
        return;
      }
      if (node.matches(INTERACTIVE)) {
        nodes.push({ id: String(ref(node)), parent: parent?.id ?? '', kind: 'control',
          role: controlKind(node), name: name(node), text: '', label: describe(node),
          pinned: false, order: nodes.length });
        return;
      }
      let here = parent;
      const direct = [...node.childNodes].some(c => c.nodeType === Node.TEXT_NODE && clean(c.data));
      if (REGION.test(tag) || ROLES.test(role) || pinned(node)) {
        here = { id: nodeRef(node), parent: parent?.id ?? '', kind: 'region', role: role || tag,
          name: clean(node.getAttribute('aria-label') || node.title).slice(0, 120), text: '',
          label: '', pinned: pinned(node), order: nodes.length };
        nodes.push(here);
      } else if (TEXT.test(tag) || (tag === 'div' && direct)) {
        here = { id: nodeRef(node), parent: parent?.id ?? '', kind: 'block', role: role || tag,
          name: '', text: '', label: '', pinned: pinned(node), order: nodes.length };
        nodes.push(here);
      }
      for (const child of (node.shadowRoot ?? node).childNodes) walk(child, here);
      if (tag === 'slot') node.assignedNodes().forEach(child => walk(child, here));
    })(document.body ?? document.documentElement, null);
    // A region usually says what it is in its first heading.
    for (const node of nodes) {
      if (node.kind !== 'region' || node.name) continue;
      const heading = nodes.find(at => /^h[1-6]$/.test(at.role) && at.text &&
        (at.parent === node.id || nodes.find(p => p.id === at.parent)?.parent === node.id));
      if (heading) node.name = clean(heading.text).slice(0, 120);
    }
    return { title: document.title, url: location.href,
      nodes: nodes.filter(n => n.kind === 'control' || n.text || n.name ||
        nodes.some(at => at.parent === n.id)) };
  }

  function find() {
    const el = refs[target - 1]?.deref();
    if (el?.isConnected) return el;
    // Frameworks re-render and replace elements under their numbers.
    // Rebind only when exactly one control still matches what that
    // number meant, context included; guessing is worse than re-reading.
    const print = prints[target - 1];
    if (print) {
      const all = [];
      (function collect(root) {
        for (const at of root.querySelectorAll('*')) {
          if (at.matches(INTERACTIVE) && visible(at)) all.push(at);
          if (at.shadowRoot) collect(at.shadowRoot);
        }
      })(document);
      const same = all.filter(at => controlKind(at) === print.kind && name(at) === print.name &&
        context(at) === print.context);
      if (same.length === 1) { refs[target - 1] = new WeakRef(same[0]); return same[0]; }
    }
    throw `element ${prefix}${target} is gone; read the page again`;
  }
  function everything(selector) {
    const all = [];
    (function collect(root) {
      all.push(...root.querySelectorAll(selector));
      for (const el of root.querySelectorAll('*')) if (el.shadowRoot) collect(el.shadowRoot);
    })(document);
    return all.filter(el => el.localName !== 'cinnamon-control' && visible(el));
  }
  const above = el => el.parentElement ?? el.getRootNode().host;
  // What css= and text= point at, or null for a plain name.
  function aimed(aim) {
    if (aim.startsWith('css=')) {
      try { return everything(aim.slice(4)); }
      catch { throw `${aim} isn't a valid CSS selector`; }
    }
    if (!aim.startsWith('text=')) return null;
    const want = clean(aim.slice(5)).toLowerCase();
    if (!want) throw 'text= needs some text';
    const holds = everything('*').filter(el => document.body?.contains(el.getRootNode().host ?? el) && clean(el.innerText).toLowerCase().includes(want));
    // Every ancestor holds the text too; the innermost one is meant. Inside
    // a control, that's the control.
    const outer = new Set(holds.map(above));
    return [...new Set(holds.filter(el => !outer.has(el)).map(el => el.closest(INTERACTIVE) ?? el))];
  }
  // The part of the page around `el` that `within` names: its row or card
  // when that has the words, else a section with them as its heading. Text
  // further out doesn't count, or "Invoice 42 was deleted" at the top of
  // the page would vouch for the only Delete button left.
  function container(el, says) {
    const ROW = 'tr,li,article,[role=row],[role=listitem],[role=option]';
    const PART = 'section,article,form,fieldset,dialog,nav,aside,header,footer,main,table,[role=dialog],[role=region],[role=group],[aria-label],[aria-labelledby]';
    let row = false;
    for (let at = above(el); at && at !== document.body && at !== document.documentElement; at = above(at)) {
      if (at.matches(ROW)) { row = true; if (says(at.innerText)) return at; }
      if (at.matches(PART)) {
        const by = at.getAttribute('aria-labelledby')?.split(/\s+/).map(id => document.getElementById(id)?.textContent).join(' ');
        if (says(at.getAttribute('aria-label')) || says(by) || says(at.querySelector('h1,h2,h3,h4,h5,h6,legend,caption')?.innerText)) return at;
      } else if (!row && says(at.innerText) && at.innerText.length <= 1000) return at;
    }
    return null;
  }
  function match() {
    const want = clean(target).toLowerCase();
    let hits = aimed(target) ?? everything(INTERACTIVE).filter(el => name(el).toLowerCase().includes(want));
    if (value !== undefined) {
      // Whole words, so "Invoice 4" isn't also Invoice 42.
      const words = clean(value).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
      if (!words) throw '--in needs some text';
      const whole = new RegExp(`(?<![\\p{L}\\p{N}])${words}(?![\\p{L}\\p{N}])`, 'iu');
      const found = hits.map(el => [el, container(el, text => whole.test(clean(text)))]).filter(([, at]) => at);
      const at = new Set(found.map(([, box]) => box));
      // The tightest container wins over one that merely surrounds it.
      hits = found.filter(([, box]) => ![...at].some(other => other !== box && box.contains(other))).map(([el]) => el);
    }
    return hits.map(el => ({ ref: ref(el), label: describe(el), near: context(el).slice(0, 60), exact: name(el).toLowerCase() === want }));
  }
  function pick() {
    const found = aimed(target);
    return { count: found.length, text: found.slice(0, 20).map(el => read(el)).join('\n') };
  }

  try {
    if (op === 'read') return { value: read() };
    if (op === 'snapshot') return { value: snapshot() };
    if (op === 'pick') return { value: pick() };
    if (op === 'has' && target.startsWith('css=')) return { value: aimed(target).length > 0 };
    if (op === 'has') return { value: (document.body?.innerText ?? '').includes(target) };
    if (op === 'match') return { value: match() };
    if (op === 'covered') {
      const hit = document.elementFromPoint(target, value);
      return { value: hit?.tagName === 'IFRAME' || hit?.shadowRoot ? '' : `<${hit?.tagName.toLowerCase() ?? 'nothing'}> "${clean(hit?.innerText).slice(0, 60)}"` };
    }
    const el = find();
    if (op === 'capture') {
      const raw = (el.matches('input,textarea') ? el.value : el.textContent) ?? '';
      const secret = raw.trim();
      if (!secret) throw 'no API key found in that element';
      if (secret.length < 8 || secret.length > 512 || /[\r\n\0]/.test(secret))
        throw 'that element does not hold a single-line API key (8-512 chars); target the key value itself';
      return { value: { secret } };
    }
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
