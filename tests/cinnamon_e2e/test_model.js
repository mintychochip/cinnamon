const assert = require('node:assert/strict');
const fs = require('node:fs');
const {examples, training, generate} = require('./train.js');

const source = fs.readFileSync(`${__dirname}/model.js`, 'utf8');
const train = training();
assert.equal(source, generate(train), 'rerun node tests/cinnamon_e2e/train.js');
const confidence = new Function(`${source}\nreturn confidence;`)();
assert.equal(confidence([]), 0);
assert.ok(confidence([{score: 1}]) > 0.9);
assert.ok(confidence([{score: 8}, {score: 8}]) < 0.05);
assert.ok(confidence([{score: 8}, {score: 7.99}]) < 0.05);

// Held-out DOM projections, not a browser test. Mixed-size cards (including
// a short card), side-by-side forms and a select menu use unseen labels.
const validation = [
  ...examples([
    ['Paris morning express', 'Reserve', 'Timetable', 'Map'],
    ['London evening express', 'Reserve', 'Timetable'],
    ['Paris afternoon local', 'Reserve', 'Map', 'Track train'],
  ], [
    ['Reserve', 'Paris morning', 0], ['Timetable', 'London', 4],
    ['Map', 'Paris afternoon', 6], ['Track train', '', 7],
    ['Reserve', '', 'ambiguous'], ['Map', 'Paris', 'ambiguous'],
    ['Reserve', 'Berlin', 'wrong-context'], ['Timetable', 'Madrid', 'wrong-context'],
    ['Refund', 'London', 'missing'], ['Board', '', 'missing'],
  ]),
  ...examples([
    ['Primary contact', 'Phone number', 'Postal code', 'City'],
    ['Backup contact optional', 'Phone number', 'City'],
  ], [
    ['Phone number', 'Backup', 3], ['City', 'Primary', 2], ['Postal code', '', 1],
    ['City', '', 'ambiguous'], ['Phone number', 'contact', 'ambiguous'],
    ['Phone number', 'Emergency', 'wrong-context'], ['City', 'Home', 'wrong-context'],
    ['Postal address', '', 'missing'], ['Fax', '', 'missing'],
  ], 'input'),
  ...examples([['', 'Default currency', 'Default language', 'Time zone']], [
    ['Default language', '', 1], ['Default currency', '', 0], ['Time zone', '', 2],
    ['Default region', '', 'missing'], ['Color scheme', '', 'missing'],
  ], 'select'),
];

function evaluate(name, rows) {
  const totals = {}, accepted = {};
  let right = 0;
  for (const {hits, category} of rows) {
    const p = confidence(hits);
    assert.ok(p >= 0 && p <= 1);
    totals[category] = (totals[category] ?? 0) + 1;
    accepted[category] = (accepted[category] ?? 0) + Number(p >= 0.5);
    if ((p >= 0.5) === (category === 'correct')) right++;
  }
  console.log(`${name}: ${right}/${rows.length} (${(100 * right / rows.length).toFixed(1)}%)`,
    'accepted:', Object.keys(totals).map(k => `${k} ${accepted[k]}/${totals[k]}`).join(', '));
  return {accepted, totals, accuracy: right / rows.length};
}

evaluate('train', train);
const {accepted, totals, accuracy} = evaluate('held-out', validation);
assert.equal(accepted.ambiguous, 0);
assert.equal(accepted['wrong-context'], 0);
// A missing label can still get a single hit: exact eligibility remains mandatory.
assert.ok(accepted.missing < totals.missing);
assert.ok(accuracy >= 0.8);
