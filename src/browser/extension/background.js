// Drives tabs for cinnamon over native messaging. Only two kinds of tab are
// ever in `driven`: ones cinnamon opened, and ones the user shared with the
// toolbar button. Chrome shows its debugging bar while any is attached, and
// Cancel there releases them.
importScripts('page.js', 'tree.js', 'mark.js');

// tab id -> { worlds: frame -> context, sessions: child -> parent, numbers: frame -> number, focus, note, baseline, doing, until, marks, queued, shooting, owner, shared, used, asked, landed, before, failed, dropped }
const driven = new Map();
const last = new Map(); // agent -> the tab it last used
const gone = new Map(); // tab id -> { why, agents }, for tabs no longer driven
let port, current, windowId, uses = 0;
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const cdp = (tabId, method, params, sessionId) => chrome.debugger.sendCommand({ tabId, ...(sessionId && { sessionId }) }, method, params);
const FRAMES = { autoAttach: true, waitForDebuggerOnStart: false, flatten: true };

function connect() {
  if (port) return;
  const mine = port = chrome.runtime.connectNative('dev.cinnamon.browser');
  mine.onMessage.addListener(async ({ id, args }) => {
    let reply;
    try { reply = { id, ok: true, ...await run(args) }; }
    catch (e) { reply = { id, ok: false, text: FOREIGN.test(e?.message) ? BLOCKED : String(e?.message ?? e) }; }
    rest();
    if (port === mine) mine.postMessage(reply);
  });
  mine.onDisconnect.addListener(() => { void chrome.runtime.lastError; if (port === mine) port = undefined; });
}
// An open port keeps this worker alive; the alarm brings back a lost one.
chrome.alarms.create('connect', { periodInMinutes: 1 });
chrome.alarms.onAlarm.addListener(connect);
chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
connect();

// -- Showing who has the tab ------------------------------------------------

// What the page says cinnamon is doing. Never what it types or runs.
const DOING = { open: 'opening a page', read: 'reading', nread: 'reading', shortlist: 'reading', changes: 'checking what changed', click: 'clicking', type: 'typing', capture: 'capturing an API key', key: 'pressing a key', wait: 'waiting for the page', shot: 'taking a screenshot', eval: 'running JavaScript', back: 'going back', close: 'closing the tab' };
const RENEW = 1500, LINGER = 1500, PATIENCE = 1000;

// Marks queue per tab so they land in order, and nothing that drives the
// page waits on one for longer than PATIENCE: a stuck page can't answer.
function mark(tabId, state, at) {
  const tab = driven.get(tabId);
  if (!tab) return Promise.resolve();
  state ??= Date.now() < tab.until ? 'busy' : 'idle';
  const args = [state, tab.doing ?? '', at?.x, at?.y].map(a => JSON.stringify(a) ?? 'undefined').join(',');
  tab.queued = (tab.queued ?? 0) + 1;
  tab.marks = (tab.marks ?? Promise.resolve()).then(async () => {
    const { frameTree } = await cdp(tabId, 'Page.getFrameTree');
    const { executionContextId } = await cdp(tabId, 'Page.createIsolatedWorld', { frameId: frameTree.frame.id, worldName: 'cinnamon' });
    await cdp(tabId, 'Runtime.evaluate', { expression: `(${cinnamonMark})(${args})`, contextId: executionContextId });
  }).catch(() => {}).finally(() => { tab.queued--; });
  return Promise.race([tab.marks, sleep(PATIENCE)]);
}
// Navigating clears a tab's badge, so renewing the mark renews that too.
function badge(tabId, on) {
  chrome.action.setBadgeText({ tabId, text: on ? 'ON' : '' }).catch(() => {});
  chrome.action.setTitle({ tabId, title: on ? 'Cinnamon controls this tab. Click to take it back' : '' }).catch(() => {});
  if (on) chrome.action.setBadgeBackgroundColor({ tabId, color: '#b5541c' }).catch(() => {});
}
function busy(tabId, op) {
  const tab = driven.get(tabId);
  tab.doing = DOING[op];
  tab.until = Infinity;
  void mark(tabId);
}
// Between two quick commands the page shouldn't flicker to waiting.
function rest() {
  for (const [tabId, tab] of driven) {
    if (tab.until !== Infinity) continue;
    tab.until = Date.now() + LINGER;
    void mark(tabId);
  }
}
setInterval(() => {
  for (const [tabId, tab] of driven) {
    badge(tabId, true);
    if (!tab.queued && !tab.shooting) void mark(tabId);
  }
}, RENEW);

async function prepare(tabId) {
  await cdp(tabId, 'Page.enable');
  await cdp(tabId, 'Target.setAutoAttach', FRAMES);
  await cdp(tabId, 'Emulation.setFocusEmulationEnabled', { enabled: true });
}
async function drive(tabId) {
  if (!driven.has(tabId)) {
    await chrome.debugger.attach({ tabId }, '1.3');
    driven.set(tabId, { worlds: new Map(), sessions: new Map(), numbers: new Map(), drops: [] });
    gone.delete(tabId);
    await prepare(tabId);
    badge(tabId, true);
    void mark(tabId);
  }
  current = tabId;
}
function forget(tabId, why) {
  if (!driven.delete(tabId)) return;
  const agents = [...last].filter(([, id]) => id === tabId).map(([owner]) => owner);
  for (const owner of agents) last.delete(owner);
  gone.set(tabId, { why, agents });
  if (gone.size > 50) gone.delete(gone.keys().next().value);
  if (current === tabId) current = [...driven.keys()].at(-1);
  badge(tabId, false);
}
// Chrome drops the debugger from a page that gains another extension's frame,
// such as a password manager's, and refuses it until the frame is gone. It says
// the target closed though the tab is still there, so the tab stays its agent's
// and the next command goes back to it. Cancel is the user's word, and final.
const FOREIGN = /URL of different extension/;
const BLOCKED = "another extension, often a password manager, has a frame in this page, and the browser lets nothing else drive a page with one. The tab is still yours: open another address in it or go back, but opening this page again won't help. If the page is needed, ask the user to turn that extension off for this site";
async function reach(tabId) {
  const tab = driven.get(tabId);
  for (let tries = 0; tab?.dropped; tries++) {
    try {
      // Still attached from a try that got no further is fine too.
      await chrome.debugger.attach({ tabId }, '1.3').catch(e => { if (!/already attached/.test(e.message)) throw e; });
      if (driven.get(tabId) !== tab) { await chrome.debugger.detach({ tabId }).catch(() => {}); throw new Error('the tab was taken back'); }
      tab.dropped = false;
      await prepare(tabId);
    } catch (e) {
      tab.dropped = true;
      if (!FOREIGN.test(e.message) || tries === 3) throw e;
      await sleep(250); // Some frames only pass through.
    }
  }
}
// Whether another extension's frame keeps cinnamon out of the page.
async function blocked(tabId) {
  try { await reach(tabId); await cdp(tabId, 'Page.getFrameTree'); return false; }
  catch (e) { if (!FOREIGN.test(e.message)) throw e; return true; }
}
// The browser's own way back skips pages nobody clicked in, which is most of
// what an agent opens, so this goes by the history itself. A page cinnamon is
// shut out of keeps its history too, leaving only the address from before.
async function goBack(tabId) {
  const tab = driven.get(tabId);
  if (await blocked(tabId)) {
    try { await chrome.tabs.goBack(tabId); }
    catch (e) {
      if (!tab.before || (await chrome.tabs.get(tabId)).url !== tab.landed) throw e;
      await chrome.tabs.update(tabId, { url: tab.before });
    }
    tab.worlds.clear();
    return;
  }
  const { currentIndex, entries } = await cdp(tabId, 'Page.getNavigationHistory');
  const entry = entries[currentIndex - 1];
  if (!entry || entry.url === 'about:blank') throw new Error('there is no page to go back to');
  await cdp(tabId, 'Page.navigateToHistoryEntry', { entryId: entry.id });
}
chrome.debugger.onDetach.addListener(({ tabId }, reason) => {
  const tab = driven.get(tabId);
  if (!tab) return;
  if (reason !== 'target_closed') return forget(tabId, reason === 'canceled_by_user' ? 'the user took it back' : `the browser detached cinnamon from it: ${reason}`);
  tab.dropped = true;
  tab.worlds.clear(); tab.sessions.clear(); tab.focus = undefined;
});
chrome.tabs.onRemoved.addListener(tabId => forget(tabId, 'it was closed'));
chrome.action.onClicked.addListener(async ({ id }) => {
  connect();
  if (driven.has(id)) { await mark(id, 'off'); await chrome.debugger.detach({ tabId: id }).catch(() => {}); forget(id, 'the user took it back'); }
  else await drive(id).then(() => { driven.get(id).shared = true; }).catch(() => chrome.action.setBadgeText({ tabId: id, text: '!' }));
});
chrome.debugger.onEvent.addListener(({ tabId, sessionId }, method, params) => {
  const tab = driven.get(tabId);
  if (!tab) return;
  if (method === 'Page.loadEventFired' && !sessionId && !tab.shooting) void mark(tabId);
  if (method === 'Page.frameNavigated') tab.worlds.delete(params.frame.id);
  if (method === 'Target.attachedToTarget') {
    if (params.targetInfo.type !== 'iframe') return;
    tab.sessions.set(params.sessionId, sessionId);
    tab.worlds.delete(params.targetInfo.targetId);
    for (const [name, value] of [['Page.enable'], ['Target.setAutoAttach', FRAMES], ['Emulation.setFocusEmulationEnabled', { enabled: true }]])
      void cdp(tabId, name, value, params.sessionId).catch(() => {});
  }
  if (method === 'Target.detachedFromTarget') tab.sessions.delete(params.sessionId);
  if (method === 'Page.javascriptDialogOpening') {
    // An open dialog freezes the page. Saying no to a question is the safe answer.
    const accept = params.type === 'alert' || params.type === 'beforeunload';
    tab.note = `The page showed ${params.type} "${params.message.slice(0, 300)}"; cinnamon ${accept ? 'accepted' : 'dismissed'} it.`;
    void cdp(tabId, 'Page.handleJavaScriptDialog', { accept }, sessionId).catch(() => {});
  }
});

// Every frame in the tab, the page itself first. Frames from other sites run
// in their own process and answer on their own debugger session.
async function frames(tabId) {
  const tab = driven.get(tabId), found = new Map();
  for (const [session, parentSession] of [[undefined, undefined], ...tab.sessions]) {
    const tree = await cdp(tabId, 'Page.getFrameTree', {}, session).catch(e => { if (!session) throw e; });
    (function walk(node, parent, root) {
      if (!node || (found.has(node.frame.id) && !root)) return;
      const { id, url, parentId } = node.frame;
      found.set(id, { id, url, session, parent: parent ?? parentId, ownerSession: root ? parentSession : session });
      for (const child of node.childFrames ?? []) walk(child, id, false);
    })(tree?.frameTree, undefined, true);
  }
  const [main, ...rest] = found.values();
  const shown = [];
  for (const frame of rest) {
    // Trackers and hidden helpers aren't part of the page the user sees.
    const box = await place(tabId, frame, found).catch(() => null);
    if (!box || box.width < 20 || box.height < 20) continue;
    if (!tab.numbers.has(frame.id)) tab.numbers.set(frame.id, tab.numbers.size + 1);
    shown.push({ ...frame, prefix: `${tab.numbers.get(frame.id)}.` });
  }
  return { all: found, list: [{ ...main, prefix: '' }, ...shown] };
}
// Where a frame's top left corner is in the tab.
async function place(tabId, frame, all) {
  const { backendNodeId } = await cdp(tabId, 'DOM.getFrameOwner', { frameId: frame.id }, frame.ownerSession);
  const { model } = await cdp(tabId, 'DOM.getBoxModel', { backendNodeId }, frame.ownerSession);
  let [x, y] = model.content;
  if (frame.ownerSession) {
    // Measured from the top of that process's own frame, so add where it sits.
    const root = [...all.values()].find(f => f.session === frame.ownerSession && f.ownerSession !== f.session);
    const outer = await place(tabId, root, all);
    x += outer.x; y += outer.y;
  }
  return { x, y, width: model.width, height: model.height, backendNodeId };
}

async function page(tabId, frame, ...args) {
  const { worlds } = driven.get(tabId);
  const expression = `(${cinnamonPage})(${[frame.prefix, ...args].map(a => JSON.stringify(a) ?? 'undefined').join(',')})`;
  for (let attempt = 0; ; attempt++) {
    try {
      if (!worlds.has(frame.id)) {
        const { executionContextId } = await cdp(tabId, 'Page.createIsolatedWorld', { frameId: frame.id, worldName: 'cinnamon' }, frame.session);
        worlds.set(frame.id, executionContextId);
      }
      const { result, exceptionDetails } = await cdp(tabId, 'Runtime.evaluate', { expression, contextId: worlds.get(frame.id), returnByValue: true }, frame.session);
      if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
      if (result.value.error) throw Object.assign(new Error(result.value.error), { final: true });
      return result.value.value;
    } catch (e) {
      worlds.delete(frame.id); // The page navigated underneath us.
      if (e.final || attempt === 2) throw e;
      await sleep(200);
      await reach(tabId);
    }
  }
}
// Finds an element by number or name in any frame. An exact name anywhere
// beats a partial one, and a tie is an error rather than a guess.
async function locate(tabId, target, within) {
  const { all, list } = await frames(tabId);
  const number = /^(\d+\.)?(\d+)$/.exec(target);
  if (number) {
    if (within !== undefined) throw new Error('a number already means one element; use --in with a name');
    const frame = list.find(f => f.prefix === (number[1] ?? ''));
    if (!frame) throw new Error(`frame ${number[1]} is gone; read the page again`);
    return { all, frame, ref: Number(number[2]) };
  }
  const hits = (await Promise.all(list.map(async frame =>
    (await page(tabId, frame, 'match', target, within).catch(e => { if (!frame.prefix) throw e; return []; })).map(hit => ({ all, frame, ...hit }))))).flat();
  const exact = hits.filter(hit => hit.exact), best = exact.length ? exact : hits;
  const inside = within === undefined ? '' : ` in "${within}"`;
  if (!best.length) throw new Error(/^(css|text)=/.test(target) ? `nothing visible on the page matches ${target}${inside}` : `nothing to use on the page is named "${target}"${inside}`);
  if (best.length > 1) throw new Error(`"${target}"${inside} matches ${best.length} elements; use a number${inside ? '' : ', or --in with text from its row or section'}: ${best.slice(0, 8).map(hit => hit.label + (hit.near ? ` near "${hit.near}"` : '')).join(' ')}`);
  return best[0];
}
async function settle(tabId) {
  await sleep(150);
  for (let i = 0; i < 100 && (await chrome.tabs.get(tabId)).status !== 'complete'; i++) await sleep(100);
}
async function where(tabId, did) {
  const { title, url } = await chrome.tabs.get(tabId), tab = driven.get(tabId);
  const note = tab?.note ? `\n${tab.note}` : '';
  if (tab) tab.note = undefined;
  return { text: `${did}\ntab ${tabId}: ${title} ${url}${note}` };
}
function webURL(value) {
  const url = URL.parse(value) ?? URL.parse(`https://${value}`);
  if (!url || !/^https?:$/.test(url.protocol)) throw new Error('only http and https pages can be opened');
  return url.href;
}

function notDriven(owner, tabId) {
  const [id, lost] = [...gone].findLast(([id, tab]) => tabId === undefined ? tab.agents.includes(owner) : id === tabId) ?? [];
  return new Error(`no such driven tab${lost ? ` (tab ${id}: ${lost.why})` : ''}; use m.browser open URL, or ask the user to click the cinnamon button on theirs`);
}
const KEYS = { Enter: 13, Tab: 9, Escape: 27, Backspace: 8, Delete: 46, ArrowUp: 38, ArrowDown: 40, ArrowLeft: 37, ArrowRight: 39, PageUp: 33, PageDown: 34, Home: 36, End: 35 };
const COUNT = { open: 1, tabs: 0, read: 0, nread: 0, shortlist: 1, changes: 0, click: 1, click_in: 2, type: 2, type_in: 3, capture: 1, capture_in: 2, key: 1, wait: 1, shot: 1, eval: 1, back: 0, close: 0 };

// Every frame's nodes as one page, with today's full rendering beside
// them. Scoring here rather than in the page gives the selector one
// vocabulary for the whole tab: a small embedded checkout would
// otherwise outrank the main page just for being small.
async function wholePage(tabId) {
  const { list } = await frames(tabId);
  const parts = await Promise.all(list.map(async frame => {
    const snap = await page(tabId, frame, 'snapshot').catch(e => { if (!frame.prefix) throw e; return null; });
    if (!snap) return null;
    return { frame, snap, full: await page(tabId, frame, 'read').catch(() => '') };
  }));
  const nodes = [];
  let full = '', order = 0;
  for (const part of parts.filter(Boolean)) {
    const { frame, snap } = part;
    if (!frame.prefix) full = part.full;
    else if (full.length + part.full.length <= 45000)
      full += `\n\n--- embedded frame ${frame.prefix.slice(0, -1)} ---\n${part.full}`;
    else if (!full.includes('[more embedded frames')) full += '\n\n[more embedded frames; not shown]';
    const root = frame.prefix ? `${frame.prefix}frame` : '';
    if (root) nodes.push({ id: root, parent: '', kind: 'region', role: 'embedded frame',
      name: snap.title, text: '', label: '', pinned: false, order: order++ });
    for (const node of snap.nodes) nodes.push({ ...node,
      id: frame.prefix + node.id,
      parent: node.parent ? frame.prefix + node.parent : root,
      order: order++ });
  }
  const main = parts[0].snap;
  return { title: main.title, url: main.url, nodes, full };
}

// The tab an agent goes on in: the last it used of those it opened. Other
// agents drive this browser too, and a shared tab is the user's, so neither
// is ever navigated away without being named.
function ownTab(owner) {
  let best;
  if (owner) for (const [id, tab] of driven) if (tab.owner === owner && !(driven.get(best)?.used > tab.used)) best = id;
  return best;
}
// Where a command that names no tab goes: this agent's last, or else one the
// user shared. Never another agent's, which may be busy with something else.
function mine(owner) {
  return last.get(owner) ?? ownTab(owner) ?? [...driven].filter(([, tab]) => tab.shared).at(-1)?.[0];
}
// Whether the tab still shows what opening `url` would. A redirect counts,
// and a page that failed doesn't.
async function showing(tabId, url) {
  const tab = driven.get(tabId), at = (await chrome.tabs.get(tabId)).url;
  if (tab.failed || (at !== url && !(tab.asked === url && tab.landed === at))) return false;
  const expression = "performance.getEntriesByType('navigation')[0]?.responseStatus ?? 0";
  const status = await cdp(tabId, 'Runtime.evaluate', { expression, returnByValue: true }).then(r => r.result.value, () => 0);
  return !(status >= 400);
}

// Goes to `url` in a tab cinnamon has, or stays when it's there already: a
// reload would lose a form half filled in, or a check the user is doing.
async function reopen(tabId, url, reload) {
  const tab = driven.get(tabId);
  current = tabId;
  tab.used = ++uses;
  busy(tabId, 'open');
  const shut = await blocked(tabId);
  if (!reload && await showing(tabId, url)) return where(tabId, `already open, and left as it was; ${shut ? BLOCKED : '--reload loads it again'}`);
  const { url: from } = await chrome.tabs.get(tabId);
  if (from !== url) tab.before = /^https?:/.test(from) ? from : undefined;
  if (shut) {
    // Leaving the page takes no debugger, and leaves the other frame behind.
    tab.failed = false;
    if (reload && (await chrome.tabs.get(tabId)).url === url) await chrome.tabs.reload(tabId);
    else await chrome.tabs.update(tabId, { url });
    tab.worlds.clear();
  // Navigating to the same address with a # in it wouldn't load anything.
  } else if (reload && (await chrome.tabs.get(tabId)).url === url) await cdp(tabId, 'Page.reload');
  else {
    const { errorText } = await cdp(tabId, 'Page.navigate', { url });
    tab.failed = !!errorText;
    if (errorText) throw new Error(`couldn't open ${url}: ${errorText}`);
  }
  await settle(tabId);
  tab.asked = url;
  tab.landed = (await chrome.tabs.get(tabId)).url;
  return where(tabId, 'opened');
}

async function run(args) {
  // Who is asking comes first. An extension too old to know refuses it, which
  // is how cinnamon finds out. Someone at a shell is no agent, and has no name.
  let owner = '', named = false;
  if (args[0] === 'as') { owner = args[1]; args = args.slice(2); }
  let tabId = owner ? mine(owner) : current;
  if (args[0] === '-t') { named = true; tabId = Number(args[1]); args = args.slice(2); }
  let [op, a, b, within] = args;
  if (!Object.hasOwn(COUNT, op) || args.length - 1 < COUNT[op]) throw new Error('see m.browser usage');
  // Scoped actions have names of their own, so that an extension too old
  // to know about scopes refuses them instead of ignoring the scope.
  if (op === 'click_in') [op, within] = ['click', b];
  else if (op === 'capture_in') [op, within] = ['capture', b];
  else if (op === 'type_in') op = 'type';
  else within = undefined;
  const inside = within === undefined ? '' : ` in "${within}"`;
  if (op === 'tabs') {
    const list = (await Promise.all([...driven.keys()].map(id => chrome.tabs.get(id).catch(() => null)))).filter(Boolean);
    return { text: list.map(t => `${t.id}${t.id === tabId ? ' (current)' : ''}: ${t.title} ${t.url}`).join('\n') || 'no tabs; open one, or ask the user to click the cinnamon button on theirs' };
  }
  if (op === 'open') {
    // Without an owner there's no tab to go on in, so it gets a new one.
    const url = webURL(a), mode = b;
    const reuse = named ? tabId : mode === 'new' ? undefined : ownTab(owner);
    if (named && !driven.has(reuse)) throw notDriven(owner, tabId);
    if (reuse !== undefined) {
      if (owner) last.set(owner, reuse);
      return reopen(reuse, url, mode === 'reload');
    }
    // Its own window, so the user's isn't taken over.
    if (windowId && !await chrome.windows.get(windowId).catch(() => null)) windowId = undefined;
    let tab;
    if (windowId) tab = await chrome.tabs.create({ windowId, url: 'about:blank' });
    else { const w = await chrome.windows.create({ url: 'about:blank', focused: false, width: 1280, height: 900 }); windowId = w.id; [tab] = w.tabs; }
    await drive(tab.id);
    driven.get(tab.id).owner = owner;
    if (owner) last.set(owner, tab.id);
    return reopen(tab.id, url);
  }
  if (!driven.has(tabId)) throw notDriven(owner, named ? tabId : undefined);
  current = tabId;
  if (owner) last.set(owner, tabId);
  driven.get(tabId).used = ++uses;
  busy(tabId, op);
  if (op !== 'back' && op !== 'close') await reach(tabId);
  switch (op) {
  case 'read': {
    const tab = driven.get(tabId), { list: [main, ...inner] } = await frames(tabId);
    let text = await page(tabId, main, 'read');
    for (const frame of inner) {
      const part = await page(tabId, frame, 'read').catch(() => null);
      if (part === null) continue;
      if (text.length + part.length > 45000) { text += '\n\n[more embedded frames; not shown]'; break; }
      text += `\n\n--- embedded frame ${frame.prefix.slice(0, -1)} ---\n${part}`;
    }
    const note = tab.note;
    tab.note = undefined;
    return { text: note ? `${text}\n\n${note}` : text };
  }
  case 'nread': case 'shortlist': case 'changes': {
    const AIM = /^(css|text)=/, goals = args.slice(1);
    if (goals.some(goal => AIM.test(goal))) {
      if (!goals.every(goal => AIM.test(goal))) throw new Error('read css= or text= targets apart from goals');
      const { title, url } = await chrome.tabs.get(tabId), { list } = await frames(tabId);
      let text = `${title}\n${url}`;
      for (const goal of goals) {
        const parts = await Promise.all(list.map(f => page(tabId, f, 'pick', goal).catch(e => { if (!f.prefix) throw e; return { count: 0, text: '' }; })));
        const count = parts.reduce((sum, part) => sum + part.count, 0);
        if (!count) throw new Error(`nothing visible on the page matches ${goal}`);
        const found = parts.map(part => part.text).filter(Boolean).join('\n');
        text += `\n\n${goal} (${count} found${parts.some(part => part.count > 20) ? ', first 20 shown' : ''})\n${found.slice(0, 12000)}${found.length > 12000 ? '\n[cut here; use a narrower selector]' : ''}`;
      }
      return { text };
    }
    // The node arms. A read sets the baseline an action doesn't, so
    // changes compares against the page as the model last saw it.
    const tab = driven.get(tabId), whole = await wholePage(tabId);
    const note = tab.note;
    tab.note = undefined;
    if (op === 'shortlist') {
      tab.baseline = whole;
      return { text: JSON.stringify({ ...cinnamonTree.shortlists(whole, args.slice(1)), note }) };
    }
    let text;
    if (op === 'nread') text = cinnamonTree.read(whole, args.slice(1));
    else if (!tab.baseline) text = cinnamonTree.read(whole, []);
    else if (tab.baseline.url !== whole.url)
      text = `The page moved from ${tab.baseline.url}, so this is the new page rather than a diff.\n\n${cinnamonTree.read(whole, [])}`;
    else text = cinnamonTree.diff(tab.baseline, whole);
    tab.baseline = whole;
    return { text: note ? `${text}\n${note}` : text };
  }
  case 'click': {
    const { all, frame, ref } = await locate(tabId, a, within);
    let { x, y, label } = await page(tabId, frame, 'click', ref);
    if (frame.prefix) {
      await sleep(100); // Scrolling reaches the outer page a moment later.
      const at = await place(tabId, frame, all);
      x += at.x; y += at.y;
      // Each page around the frame could be covering it.
      for (let outer = all.get(frame.parent); outer; outer = all.get(outer.parent)) {
        const from = outer.parent ? await place(tabId, outer, all) : { x: 0, y: 0 };
        const by = await page(tabId, { ...outer, prefix: '' }, 'covered', x - from.x, y - from.y);
        if (by) throw new Error(`${label} is covered by ${by}`);
      }
    }
    const mouse = (type, more) => cdp(tabId, 'Input.dispatchMouseEvent', { type, x, y, ...more });
    void mark(tabId, 'busy', { x, y });
    await mouse('mouseMoved');
    await mouse('mousePressed', { button: 'left', buttons: 1, clickCount: 1 });
    await mouse('mouseReleased', { button: 'left', clickCount: 1 });
    if (driven.has(tabId)) driven.get(tabId).focus = frame.session;
    await settle(tabId);
    return where(tabId, `clicked ${label}${inside}`);
  }
  case 'type': {
    const { frame, ref } = await locate(tabId, a, within);
    const { label, done } = await page(tabId, frame, 'type', ref, b);
    driven.get(tabId).focus = frame.session;
    if (!done) {
      if (b) await cdp(tabId, 'Input.insertText', { text: b }, frame.session);
      else await press(tabId, 'Delete');
    }
    return where(tabId, `filled ${done ?? label}${inside}`);
  }
  case 'capture': {
    const { frame, ref } = await locate(tabId, a, within);
    const { secret } = await page(tabId, frame, 'capture', ref);
    return { text: 'captured', secret };
  }
  case 'key':
    if (!KEYS[a]) throw new Error(`keys: ${Object.keys(KEYS).join(' ')}`);
    await press(tabId, a);
    await settle(tabId);
    return where(tabId, `pressed ${a}`);
  case 'wait': {
    const seconds = b === undefined ? 15 : Number(b);
    if (!(seconds >= 0 && seconds <= 100)) throw new Error('SECONDS must be 0 to 100');
    for (const end = Date.now() + seconds * 1000; ;) {
      await reach(tabId);
      const { list } = await frames(tabId);
      const seen = await Promise.all(list.map(f => page(tabId, f, 'has', a).catch(e => { if (!f.prefix) throw e; return false; })));
      if (seen.includes(true)) return where(tabId, `found "${a}"`);
      if (Date.now() > end) throw new Error(`"${a}" didn't appear in ${seconds}s`);
      await sleep(200);
    }
  }
  case 'shot': {
    // The picture is of the page, so the mark steps out of it.
    const tab = driven.get(tabId);
    tab.shooting = true;
    try {
      await mark(tabId, 'hide');
      return { text: '', image: (await cdp(tabId, 'Page.captureScreenshot', { format: 'png' })).data };
    } finally { tab.shooting = false; }
  }
  case 'eval': {
    const { result, exceptionDetails } = await cdp(tabId, 'Runtime.evaluate', { expression: a, returnByValue: true, awaitPromise: true, userGesture: true });
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
    return { text: typeof result.value === 'string' ? result.value : JSON.stringify(result.value) ?? 'undefined' };
  }
  case 'back':
    await goBack(tabId);
    await settle(tabId);
    return where(tabId, 'went back');
  case 'close':
    await chrome.tabs.remove(tabId);
    forget(tabId, 'it was closed');
    return { text: `closed tab ${tabId}` };
  }
}
async function press(tabId, key) {
  const event = { key, code: key, windowsVirtualKeyCode: KEYS[key] };
  // Keys go to the frame last clicked or typed in, if it's still there.
  const tab = driven.get(tabId), focus = tab.sessions.has(tab.focus) ? tab.focus : undefined;
  await cdp(tabId, 'Input.dispatchKeyEvent', { type: 'keyDown', ...event, ...(key === 'Enter' && { text: '\r' }) }, focus);
  if (driven.has(tabId)) await cdp(tabId, 'Input.dispatchKeyEvent', { type: 'keyUp', ...event }, driven.get(tabId).sessions.has(focus) ? focus : undefined).catch(() => {});
}
