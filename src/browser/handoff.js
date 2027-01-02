'use strict';
// Everything that comes from the page being shown is put in as text, never as markup.
const $ = id => document.getElementById(id);
const store = 'sairen-handoff';
let key = location.hash.slice(1), session = '', busy = false, over = false, wide = 100, seen = '', misses = 0;
// Out of the address bar and the history.
if (key) history.replaceState(null, '', location.pathname);
else session = sessionStorage.getItem(store) ?? '';

async function call(action, body = {}) {
  let got;
  try {
    const reply = await fetch(action, {
      method: 'POST', cache: 'no-store', credentials: 'omit', referrerPolicy: 'no-referrer',
      headers: { authorization: `Bearer ${session || key}`, 'content-type': 'application/json' },
      body: JSON.stringify(body),
    });
    got = await reply.json();
  } catch { return { ok: false, text: "Couldn't reach Cinnamon. Check your connection." }; }
  if (got.over) finish(got.text);
  return got;
}
function finish(text) {
  over = true;
  session = key = '';
  sessionStorage.removeItem(store);
  $('shot').removeAttribute('src');
  $('text').value = '';
  $('live').hidden = true;
  $('start').hidden = false;
  $('take').hidden = true;
  $('lead').textContent = text;
}
const note = text => { $('note').textContent = text; };
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

async function look() {
  const got = await call('look');
  if (over) return;
  if (!got.ok) { if (++misses > 1) note(got.text || "Couldn't get a picture."); return; }
  misses = 0;
  $('site').textContent = got.site;
  if (got.image !== seen) { seen = got.image; $('shot').src = `data:image/png;base64,${got.image}`; }
}
// One thing at a time, each followed by a look at what it did.
async function act(action, body, working) {
  if (busy || over) return { ok: false };
  busy = true;
  $('view').classList.add('busy');
  for (const button of document.querySelectorAll('#live button')) button.disabled = true;
  if (working) note(working);
  const got = await call(action, body);
  if (!over) {
    if (got.ok) note('Tap a field to type in it.');
    else note(got.text || "That didn't work. Try again.");
    await look();
  }
  for (const button of document.querySelectorAll('#live button')) button.disabled = false;
  $('view').classList.remove('busy');
  busy = false;
  return got;
}

function zoom(to, x = .5, y = 0) {
  wide = to;
  const view = $('view'), shot = $('shot');
  shot.style.width = `${wide}%`;
  view.scrollLeft = x * shot.clientWidth - view.clientWidth / 2;
  view.scrollTop = y * shot.clientHeight - view.clientHeight / 4;
}
async function begin(spot) {
  $('start').hidden = true;
  $('live').hidden = false;
  await look();
  await $('shot').decode().catch(() => {});
  let box = [];
  try { box = JSON.parse(spot || '[]').map(Number); } catch { /* The page's word, so it may be anything. */ }
  if (box.length === 4 && box.every(Number.isFinite) && box[2] > box[0])
    zoom(Math.min(400, Math.max(100, 85 / (box[2] - box[0]))), (box[0] + box[2]) / 2, box[1]);
  for (;;) {
    await sleep(2000);
    if (over) return;
    if (!busy && !document.hidden) await look();
  }
}

$('take').onclick = async () => {
  $('take').disabled = true;
  const got = await call('claim');
  $('take').disabled = false;
  if (!got.ok) { if (!over) $('lead').textContent = got.text; return; }
  session = got.session;
  key = '';
  sessionStorage.setItem(store, session);
  begin(got.spot);
};

$('shot').onclick = async event => {
  const box = $('shot').getBoundingClientRect();
  $('entry').hidden = true;
  const got = await act('tap', { x: (event.clientX - box.left) / box.width, y: (event.clientY - box.top) / box.height }, 'Tapping…');
  if (!got.ok) return;
  let found;
  try { found = JSON.parse(got.text); } catch { return; }
  if (found.kind === 'none') note("There's nothing to tap there.");
  if (found.kind === 'frame') note("That part comes from another site and can't be tapped here. Tab and Enter may reach it.");
  if (found.kind === 'file') note("Files can't be picked from here.");
  if (found.kind !== 'field' && found.kind !== 'select') return;
  const text = $('text'), choice = $('choice'), list = found.kind === 'select';
  text.hidden = list;
  choice.hidden = !list;
  $('label').textContent = String(found.label || (list ? 'Choose' : 'Type here'));
  $('label').htmlFor = list ? 'choice' : 'text';
  if (list) {
    choice.replaceChildren(...[].concat(found.options ?? []).map(o => new Option(String(o), String(o))));
    choice.value = String(found.value);
  } else {
    text.type = ['password', 'email', 'tel', 'url', 'number'].includes(found.type) ? found.type : 'text';
    text.inputMode = /^(numeric|decimal|tel|email|url|search)$/.test(found.mode) ? found.mode : '';
    text.autocomplete = /^[a-z -]{1,60}$/.test(found.complete) ? found.complete : 'off';
    text.value = String(found.value ?? '');
  }
  $('entry').hidden = false;
  note(list ? 'Choose, then press Fill in.' : 'Type, then press Fill in.');
  (list ? choice : text).focus();
};
$('entry').onsubmit = async event => {
  event.preventDefault();
  const field = $('text').hidden ? $('choice') : $('text');
  const got = await act('type', { text: field.value }, 'Filling in…');
  if (!got.ok) return;
  $('text').value = '';
  $('entry').hidden = true;
  field.blur();
  note('Filled in. Tap the next field, or Enter to submit.');
};

$('zoom').onclick = () => {
  const view = $('view'), shot = $('shot');
  const x = (view.scrollLeft + view.clientWidth / 2) / shot.clientWidth, y = (view.scrollTop + view.clientHeight / 4) / shot.clientHeight;
  zoom(wide >= 300 ? 100 : wide >= 200 ? 300 : 200, x, y);
};
$('back').onclick = () => act('back', {}, 'Going back…');
$('up').onclick = () => act('scroll', { y: -.6 });
$('down').onclick = () => act('scroll', { y: .6 });
$('tab').onclick = () => act('key', { text: 'Tab' });
$('enter').onclick = () => act('key', { text: 'Enter' }, 'Submitting…');
for (const [id, said] of [['done', 'Cinnamon has the browser back and is carrying on. You can close this page.'], ['stop', 'Cinnamon has the browser back. You can close this page.']])
  $(id).onclick = async () => { const got = await act(id, {}, 'Handing it back…'); if (got.ok) finish(got.text || said); };

if (session) begin('');
else if (!key) finish('Open the link Cinnamon showed you.');
