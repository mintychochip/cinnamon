// Joined with the extension's pure cinnamonTree inside a private closure.
const selectors = {
  click: 'button', check: 'input[type=checkbox]', select: 'select',
  fill: 'input:not([type]),input[type=text],input[type=email],textarea',
};
const clean = s => s.replace(/\s+/g, ' ').trim().toLowerCase();
function labelText(label) {
  // Most labels wrap just one input, which contributes no text.
  if (!label.querySelector("select,textarea")) return label.textContent;
  const copy = label.cloneNode(true);
  copy.querySelectorAll("select,textarea").forEach(child => child.remove());
  return copy.textContent;
}

const stats = {builds: 0, cached: 0, labels: 0};
// Reuse expensive label projections for unchanged controls. Membership,
// visibility, context and IDF must be reevaluated after structural changes.
const labels = new WeakMap();
function labelFor(el) {
  const aria = el.getAttribute("aria-label");
  if (aria !== null) return aria;
  const source = el.labels?.[0];
  if (!source) return el.textContent;
  const text = source.innerHTML;
  const cached = labels.get(source);
  if (cached?.text === text) return cached.name;
  const name = labelText(source);
  stats.labels++;
  labels.set(source, {text, name});
  return name;
}
const indexes = new Map();
const invalidate = () => indexes.clear();
const changes = new MutationObserver(invalidate);
changes.observe(document, {subtree: true, childList: true, attributes: true, characterData: true});
const refreshEvents = ["resize", "transitionend", "animationend", "input", "change"];
for (const event of refreshEvents) addEventListener(event, invalidate, true);
function dispose() {
  changes.disconnect();
  for (const event of refreshEvents) removeEventListener(event, invalidate, true);
}

function snapshot(root, step) {
  if (changes.takeRecords().length) invalidate();
  const key = step.action + Boolean(step.context);
  if (root === document && indexes.has(key)) return indexes.get(key);
  stats.builds++;
  const elements = [], nodes = [];
  for (const el of root.querySelectorAll(selectors[step.action])) {
    if (!el.checkVisibility({checkVisibilityCSS: true, checkOpacity: true}) ||
        el.closest('[inert],[aria-hidden=true]')) continue;
    const scope = step.context && el.closest('tr,article,li,[role=dialog],section,form');
    // Keep inline controls from merging with preceding context (42Delete).
    let text = '';
    if (scope) {
      const walker = document.createTreeWalker(scope, NodeFilter.SHOW_TEXT);
      while (walker.nextNode()) {
        const parent = walker.currentNode.parentElement;
        if (!parent.closest('button,select,textarea,script,style') &&
            parent.checkVisibility({checkVisibilityCSS: true, checkOpacity: true}))
          text += ' ' + walker.currentNode.data;
      }
    }
    const id = elements.push(el) - 1;
    nodes.push({id, order: id, kind: 'control', role: el.localName, name: labelFor(el), text});
  }
  const index = {elements, nodes, decisions: new Map()};
  if (root === document) indexes.set(key, index);
  return index;
}

function choose(root, step, exact = false) {
  const index = snapshot(root, step);
  const {elements, nodes, decisions} = index;
  const key = JSON.stringify([step.name, step.context, exact]);
  if (decisions.has(key)) {
    stats.cached++;
    return available(decisions.get(key));
  }
  // A high score alone never authorizes an action. Require a unique exact
  // label and a bounded context phrase (invoice 42 must not match 420).
  const bounded = s => ' ' + clean(s).replace(/[^\p{L}\p{N}]+/gu, ' ') + ' ';
  const name = clean(step.name), context = step.context && bounded(step.context);
  const eligible = nodes.filter(n => clean(n.name) === name &&
    (!context || bounded(n.text).includes(context)));
  if (eligible.length > 1) throw Error(`Ambiguous control: ${step.name}`);
  if (!eligible.length) return null;
  const target = eligible[0];
  if (!exact) {
    index.search ??= cinnamonTree.prepare(nodes);
    const hits = index.search(`${step.name} ${step.context}`, 2);
    if (hits[0]?.id !== target.id || confidence(hits) < 0.5 ||
        (hits.length > 1 && hits[0].score <= hits[1].score * 1.05))
      throw Error(`Uncertain ranking: ${step.name}`);
  }
  const el = elements[target.id];
  decisions.set(key, el);
  return available(el);
}

function available(el) {
  if (!el.isConnected || !el.checkVisibility({checkVisibilityCSS: true, checkOpacity: true})) return null;
  if (el.matches(':disabled') || el.closest('[aria-disabled=true]') || el.readOnly) return null;
  return el;
}

async function resolve(step, timeout, exact) {
  const deadline = performance.now() + timeout;
  for (;;) {
    const el = choose(document, step, exact);
    if (el) return el;
    const remaining = deadline - performance.now();
    if (remaining <= 0) throw Error(`Unavailable: ${step.name}`);
    await new Promise(done => {
      const observer = new MutationObserver(wake);
      const timer = setTimeout(wake, remaining);
      function wake() {
        clearTimeout(timer);
        observer.disconnect();
        for (const event of refreshEvents) removeEventListener(event, wake, true);
        invalidate();
        done();
      }
      for (const event of refreshEvents) addEventListener(event, wake, true);
      observer.observe(document, {subtree: true, childList: true, attributes: true, characterData: true});
    });
  }
}

async function batch([steps, timeout, exact]) {
  for (const step of steps) {
    const el = await resolve(step, timeout, exact);
    if (step.action === 'click') el.click();
    else if (step.action === 'check') {
      if (!el.checked) el.click();
      if (!el.checked) throw Error(`Checkbox unchanged: ${step.name}`);
    } else {
      el.value = step.value;
      if (el.value !== step.value) throw Error(`Invalid value: ${step.name}`);
      for (const type of ['input', 'change']) el.dispatchEvent(new Event(type, {bubbles: true}));
    }
  }
}
// Only resolve here. Native input is sent by the CDP client, never by JS.
let clicked = false;
function watchClick(el) {
  clicked = false;
  el.addEventListener("click", event => { clicked = event.isTrusted; }, {once: true, capture: true});
}
async function target(step, timeout, preview = false, pointerOnly = false) {
  const end = performance.now() + timeout;
  let previous;
  while (performance.now() < end) {
    const el = await resolve(step, end - performance.now(), false);
    if (step.action === 'check' && el.checked) return {skip: true};
    if (previous?.el !== el && !pointerOnly) {
      el.scrollIntoView({block: 'center', inline: 'nearest', behavior: preview ? 'smooth' : 'instant'});
      if (preview) await new Promise(done => setTimeout(done, 150));
    }
    if (!preview && !pointerOnly && (step.action === 'fill' || step.action === 'select')) {
      el.focus({preventScroll: true});
      if (step.action === 'fill') el.select();
      if (document.activeElement !== el || choose(document, step) !== el)
        throw Error(`Focus changed: ${step.name}`);
      if (step.action === 'fill') return {};
      const options = Array.from(el.options).filter(o => !o.matches(':disabled'));
      const option = options.find(o => o.value === step.value);
      if (!option || el.multiple) throw Error(`Invalid option: ${step.name}`);
      if (el.value === step.value) return {skip: true};
      // Use one keystroke: intermediate selection changes can submit a form.
      if (options[0] === option) return {key: 'Home'};
      if (options.at(-1) === option) return {key: 'End'};
      const delta = options.indexOf(option) - options.indexOf(el.selectedOptions[0]);
      if (Math.abs(delta) === 1) return {key: delta > 0 ? 'ArrowDown' : 'ArrowUp'};
      throw Error(`No single-key selection: ${step.name}`);
    }
    // Unpaced headless frames can share a timestamp. Require independent
    // samples, and never accept a stationary instant in an active animation.
    if (previous && performance.now() - previous.time < 1)
      await new Promise(done => setTimeout(done, 1));
    await new Promise(requestAnimationFrame);
    if (choose(document, step) !== el) continue;
    const rect = el.getBoundingClientRect();
    const x = rect.x + rect.width / 2, y = rect.y + rect.height / 2;
    if (previous?.el === el && previous.x === x && previous.y === y &&
        previous.width === rect.width && previous.height === rect.height &&
        el.contains(document.elementFromPoint(x, y)) && !animating(el)) {
      if (preview) {
        await new Promise(done => setTimeout(done, 100));
        const after = el.getBoundingClientRect();
        if (choose(document, step) !== el || after.x !== rect.x || after.y !== rect.y ||
            !el.contains(document.elementFromPoint(x, y))) continue;
      } else watchClick(el);
      return {x, y};
    }
    previous = {el, x, y, width: rect.width, height: rect.height, time: performance.now()};
  }
  throw Error(`Blocked or moving: ${step.name}`);
}
function animating(el) {
  for (let node = el; node; node = node.parentElement) {
    if (node.getAnimations().some(a => a.playState === "running")) return true;
  }
  return false;
}
function verify(step) {
  if ((step.action === "click" || step.action === "check") && !clicked)
    throw Error(`Trusted click not received: ${step.name}`);
  if (step.action === "click") return;
  const el = choose(document, step);
  if (!el || (step.action === 'check' ? !el.checked : el.value !== step.value))
    throw Error(`Action did not stick: ${step.name}`);
}
return {
  target, verify, stats,
  batch: args => batch(args).finally(dispose),
  query: (root, query) => choose(root, JSON.parse(query)),
  queryAll(root, query) {
    const el = this.query(root, query);
    return el ? [el] : [];
  },
};
