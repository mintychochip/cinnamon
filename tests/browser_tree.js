// The node selector against labeled goals, without a browser or a model.
// Run it with: node tests/browser_tree.js
//
// These fixtures are the tuning loop. A ranking change that loses the
// right node here won't be rescued by a model later, and a model A/B is
// far too slow and noisy to tune weights against.
const assert = require('node:assert');
const tree = require('../src/browser/extension/tree.js');

let order = 0;
const region = (id, parent, role, name = '', pinned = false) =>
  ({ id, parent, kind: 'region', role, name, text: '', label: '', pinned, order: order++ });
const block = (id, parent, role, text, pinned = false) =>
  ({ id, parent, kind: 'block', role, name: '', text, label: '', pinned, order: order++ });
const control = (id, parent, role, name) =>
  ({ id: String(id), parent, kind: 'control', role, name, text: '', label: `[${id} ${role} ${JSON.stringify(name)}]`, pinned: false, order: order++ });

// A dashboard with a hundred invoices, each with the same two buttons,
// plus navigation, a cookie dialog and a settings form.
function dashboard() {
  order = 0;
  const nodes = [
    region('r1', '', 'navigation', 'Primary'),
    control(1, 'r1', 'link', 'Home'), control(2, 'r1', 'link', 'Settings'),
    control(3, 'r1', 'link', 'Sign out'),
    region('r2', '', 'main', 'Invoices'),
    block('r3', 'r2', 'h1', 'Invoices'),
    region('r4', 'r2', 'table'),
  ];
  let next = 10;
  for (let i = 1; i <= 100; i++) {
    nodes.push(block(`r${100 + i}`, 'r4', 'tr', `Invoice ${i} $${i * 37} due May ${1 + i % 28} ${i === 42 ? 'Acme Corporation' : 'Customer ' + i}`));
    nodes.push(control(next++, `r${100 + i}`, 'button', 'Delete'));
    nodes.push(control(next++, `r${100 + i}`, 'link', 'Download'));
  }
  nodes.push(region('r5', '', 'form', 'Notifications'));
  nodes.push(control(500, 'r5', 'checkbox', 'Email me a weekly summary'));
  nodes.push(control(501, 'r5', 'button', 'Save preferences'));
  nodes.push(region('r6', '', 'dialog', 'Cookies', true));
  nodes.push(block('r7', 'r6', 'p', 'We use cookies to remember your session.', true));
  nodes.push(control(502, 'r6', 'button', 'Accept'));
  return { title: 'Invoices', url: 'http://localhost/invoices', nodes, full: 'x'.repeat(30000) };
}

const page = dashboard();
const top = (query, n = 8) => tree.search(page.nodes, query, n).map(hit => hit.id);

// The case the whole design exists for: identical labels, real context.
// Invoice 42's row is r142 and its Delete button is the first control
// the loop gave that row.
const del42 = page.nodes.find(n => n.parent === 'r142' && n.name === 'Delete').id;
assert(top('delete invoice 42 Acme').slice(0, 3).includes(del42) ||
       top('delete invoice 42 Acme').slice(0, 3).includes('r142'),
  `invoice 42 should rank at the top, got ${top('delete invoice 42 Acme')}`);
assert(top('Acme Corporation')[0] === 'r142' || top('Acme Corporation').slice(0, 2).includes(del42));
assert(top('weekly summary email').includes('500'), 'the checkbox should be findable');
assert(top('sign out').includes('3'));
// Synonyms carry the words the model uses to the words the page uses.
assert(top('logout').includes('3'), `logout should find Sign out, got ${top('logout')}`);
assert(top('remove invoice 42').length > 0);
// Nothing overlapping means no hits at all, never a low-scoring guess.
assert.deepStrictEqual(tree.search(page.nodes, 'quantum chromodynamics'), []);
assert.deepStrictEqual(tree.search(page.nodes, 'the a of'), []);

// A goal read is small, carries the row as context, and never hides the
// dialog that's covering the page.
const read = tree.read(page, ['delete invoice 42 Acme']);
assert(read.length < 7000, `goal read too big: ${read.length}`);
assert(read.includes('Invoice 42'), read);
assert(read.includes('Cookies') && read.includes('Accept'), 'pinned dialog must ride along');
assert(!read.includes('Invoice 99'), 'unrelated rows stay out');

// No match, and no goal, both give an outline rather than nothing.
for (const args of [[], ['quantum chromodynamics']]) {
  const out = tree.read(page, args);
  assert(out.includes('[r2 main "Invoices"]') && out.length < 9000, out.slice(0, 400));
}
assert(tree.read(page, ['quantum']).includes('Nothing on the page matched'));

// A region by number, a small page whole, and full on request.
assert(tree.read(page, ['r5']).includes('Save preferences'));
const small = { ...page, full: 'Tiny page\n[1 button "Go"]\n' };
assert.strictEqual(tree.read(small, ['anything']), small.full);
assert.strictEqual(tree.read(page, ['full']), page.full);

// Several goals share one budget and don't repeat a node.
const both = tree.read(page, ['invoice 42 Acme', 'weekly summary']);
assert(both.includes('Invoice 42') && both.includes('weekly summary'), both);

// Shortlists are data for the decision model, with block text attached.
const list = tree.shortlists(page, ['delete invoice 42']);
assert(list.queries[0].candidates.length >= 1 && list.queries[0].candidates.length <= 8);
assert(list.queries[0].candidates.every(c => c.id && c.block));
assert(list.pinned.includes('Cookies'));
assert(tree.shortlists(small, ['x']).text === small.full);

// Changes: an error appears, a row goes, a value moves.
const after = dashboard();
after.nodes = after.nodes.filter(n => n.id !== 'r142' && n.parent !== 'r142');
after.nodes.find(n => n.id === 'r3').text = 'Invoices (99)';
after.nodes.push(block('r900', 'r2', 'p', 'Invoice 42 was deleted.', true));
const changed = tree.diff(page, after);
assert(changed.includes('appeared:') && changed.includes('was deleted'), changed);
assert(changed.includes('went away:') && changed.includes('changed:'), changed);
assert(tree.diff(page, page).includes('Nothing on the page changed'));

// Recall over labeled goals, printed so a tuning change shows its cost.
const labeled = [
  ['delete invoice 42 Acme', ['r142', del42]],
  ['download invoice 7', ['r107']],
  ['weekly summary email', ['500', 'r5']],
  ['save preferences', ['501']],
  ['sign out', ['3']],
  ['settings', ['2']],
  ['cookies accept', ['502', 'r6']],
  ['invoice 88', ['r188']],
];
let first = 0, found = 0;
for (const [query, right] of labeled) {
  const hits = top(query, 8);
  if (right.includes(hits[0])) first++;
  if (hits.some(id => right.includes(id))) found++;
  else console.log(`miss: ${query} -> ${hits.join(',')}`);
}
console.log(`labeled goals: top-1 ${first}/${labeled.length}, recall@8 ${found}/${labeled.length}`);
assert(found === labeled.length, 'every labeled goal should be in the shortlist');
console.log('ok browser tree');
