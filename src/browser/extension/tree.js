// The page as nodes, and the choices made over them: ranking a goal
// against the tree, rendering only what the model needs, and saying what
// changed since it last looked. This file is pure on purpose. It knows
// nothing about the DOM or Chrome, so background.js can hand it every
// frame's nodes at once and a test can hand it fixtures, and the ranking
// it produces is the same either way.
//
// A node is { id, parent, kind, role, name, text, label, pinned, order }.
// Controls keep the numbers read has always given them and arrive with
// their label already written, because page.js knows about passwords and
// checked boxes. Regions and text blocks use r-numbers. Text belongs to
// the block that directly holds it, never to its ancestors too, or a
// paragraph would outvote the button beside it several times over.

const cinnamonTree = (() => {
  // Guesses the fixtures and the A/B runs get to tune. A page that fits
  // in SMALL comes back whole: narrowing it would save nothing worth a
  // turn. BUDGET caps a goal read or a skeleton, PINNED keeps a huge
  // dialog from eating the whole budget on its own.
  const SMALL = 6000, BUDGET = 6000, PINNED = 1500;

  // The words people use for the same button. True embeddings would
  // cover more, but they'd also mean a download or sending a logged-in
  // page somewhere, and interface verbs are a short list.
  const SYNONYMS = {
    login: ['sign', 'in', 'log'], signin: ['log', 'in'], logout: ['sign', 'out', 'log'],
    buy: ['checkout', 'purchase', 'order', 'pay'], checkout: ['buy', 'pay', 'order'],
    delete: ['remove', 'trash'], remove: ['delete'], edit: ['change', 'update', 'modify'],
    save: ['apply', 'update', 'submit'], submit: ['send', 'save'], send: ['submit'],
    search: ['find', 'filter', 'query'], settings: ['preferences', 'options', 'config'],
    price: ['cost', 'total'], total: ['price', 'sum'], cart: ['basket', 'bag'],
    account: ['profile'], help: ['support'], close: ['dismiss', 'cancel'],
    next: ['continue'], continue: ['next'], add: ['create', 'new'], create: ['add', 'new'],
  };
  const STOP = new Set('the a an to of in on for and or with at is it this that i me my we you please page button link click find show get'.split(' '));

  function stem(word) {
    for (const end of ['ing', 'ed', 'es', 's'])
      if (word.length > end.length + 2 && word.endsWith(end)) return word.slice(0, -end.length);
    return word;
  }
  function tokens(text) {
    return (String(text ?? '').toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [])
      .map(stem).filter(word => word.length > 1 || /\d/.test(word));
  }
  const clean = s => String(s ?? '').replace(/\s+/g, ' ').trim();
  const clip = (s, n) => s.length > n ? s.slice(0, n - 1).trimEnd() + '…' : s;

  // -- The tree, indexed ----------------------------------------------------

  function index(nodes) {
    const byId = new Map(nodes.map(node => [node.id, node]));
    const children = new Map(nodes.map(node => [node.id, []]));
    const roots = [];
    for (const node of nodes) {
      if (node.parent && children.has(node.parent)) children.get(node.parent).push(node);
      else roots.push(node);
    }
    const ancestors = node => {
      const out = [];
      for (let at = byId.get(node.parent); at; at = byId.get(at.parent)) out.unshift(at);
      return out;
    };
    const descendants = node => {
      const out = [];
      (function walk(at) { for (const child of children.get(at.id)) { out.push(child); walk(child); } })(node);
      return out;
    };
    return { nodes, byId, children, roots, ancestors, descendants };
  }

  function title(node) {
    if (node.kind === 'control') return node.label;
    const what = node.name ? `${node.role || node.kind} ${JSON.stringify(clip(clean(node.name), 60))}` : (node.role || node.kind);
    return `[${node.id} ${what}]`;
  }
  // Where a node lives, in one line. This is the piece that tells thirty
  // Delete buttons apart, so blocks contribute their text rather than
  // their tag name.
  function breadcrumb(tree, node) {
    return tree.ancestors(node).map(at =>
      at.kind === 'block' && at.text ? clip(clean(at.text), 90) : title(at)).filter(Boolean).join(' > ');
  }

  // -- Ranking a goal against the nodes -------------------------------------

  // One document per node, fields weighted by repetition in the count
  // rather than in the text. A control's own name is short, so its row
  // or form has to speak for it; a region has little text of its own, so
  // the names inside it do.
  function document(tree, node) {
    const counts = new Map();
    const add = (text, weight) => {
      for (const word of tokens(text)) counts.set(word, (counts.get(word) ?? 0) + weight);
    };
    add(node.name, 4);
    add(node.text, 2);
    add(node.role, 1);
    for (const at of tree.ancestors(node)) { add(at.name, 1); add(at.text, 1); }
    if (node.kind !== 'control')
      for (const at of tree.descendants(node).slice(0, 60)) add(at.name, 1);
    return counts;
  }

  function search(nodes, query, limit = 8) {
    return prepare(nodes)(query, limit);
  }

  // Callers holding an immutable snapshot can reuse its weighted vectors.
  function prepare(nodes) {
    const tree = index(nodes);
    const docs = nodes.map(node => document(tree, node));
    const seen = new Map();
    for (const doc of docs) for (const word of doc.keys()) seen.set(word, (seen.get(word) ?? 0) + 1);
    const idf = word => 1 + Math.log((1 + nodes.length) / (1 + (seen.get(word) ?? 0)));

    return (query, limit = 8) => rank(nodes, docs, idf, query, limit);
  }

  function rank(nodes, docs, idf, query, limit) {
    const wanted = new Map(), asked = new Set();
    for (const word of tokens(query)) {
      if (STOP.has(word)) continue;
      asked.add(word);
      wanted.set(word, Math.max(wanted.get(word) ?? 0, 1));
      for (const other of SYNONYMS[word] ?? []) {
        const term = stem(other);
        if (!STOP.has(term)) wanted.set(term, Math.max(wanted.get(term) ?? 0, 0.5));
      }
    }
    if (!wanted.size) return [];
    const phrase = clean(query).toLowerCase();

    const hits = [];
    nodes.forEach((node, i) => {
      const doc = docs[i];
      let score = 0, overlap = 0, mine = 0;
      for (const [word, weight] of wanted) {
        const count = doc.get(word);
        if (!count) continue;
        overlap++;
        if (asked.has(word)) mine++;
        score += weight * idf(word) * Math.sqrt(count);
      }
      // Some word has to actually be there. A score alone can't say
      // "nothing matches", which is the failure hashed vectors have.
      if (!overlap) return;
      let length = 0;
      for (const count of doc.values()) length += count;
      score /= Math.sqrt(Math.max(1, length)) / 4;
      // Sharing one word with the goal isn't serving it. Without a
      // steep factor here, a navigation link called "Section 42"
      // outranks invoice 42's row on brevity alone.
      score *= 0.25 + 0.75 * mine / asked.size;
      if (phrase.length > 2 && clean(node.name).toLowerCase().includes(phrase)) score += 6;
      else if (phrase.length > 2 && clean(node.text).toLowerCase().includes(phrase)) score += 3;
      score *= node.kind === 'control' ? 1.15 : node.kind === 'region' ? 0.85 : 1;
      hits.push({ id: node.id, score, order: node.order });
    });
    return hits.sort((a, b) => b.score - a.score || a.order - b.order).slice(0, limit)
      .map(({ id, score }) => ({ id, score }));
  }

  // -- Rendering ------------------------------------------------------------

  // A node with enough around it to act on: where it is, its own text,
  // and the controls that share its parent. Regions expand one level of
  // real content, because a region alone is usually a heading.
  function block(tree, node, budget = BUDGET) {
    const lines = [];
    const where = breadcrumb(tree, node);
    if (node.kind === 'control') {
      if (where) lines.push(where);
      const kin = (tree.children.get(node.parent) ?? []).filter(at => at.kind === 'control');
      lines.push('  ' + (kin.length && kin.length <= 8 ? kin : [node]).map(at => at.label).join(' '));
    } else {
      if (where) lines.push(where);
      lines.push(title(node) + (node.text ? ' ' + clip(clean(node.text), 400) : ''));
      let used = lines.join('\n').length;
      for (const at of tree.descendants(node)) {
        if (used > budget) { lines.push('  …'); break; }
        if (at.kind === 'region') continue;
        const line = at.kind === 'control' ? '  ' + at.label
          : at.text ? '  ' + clip(clean(at.text), 300) : '';
        if (line && !lines.includes(line)) { lines.push(line); used += line.length + 1; }
      }
    }
    return lines.join('\n');
  }

  // Dialogs, alerts and form errors, however badly they score. Hiding
  // the banner that covers the button would flatter every number except
  // whether the task worked.
  function pinned(tree) {
    const out = [];
    let used = 0;
    for (const node of tree.nodes) {
      if (!node.pinned || tree.ancestors(node).some(at => at.pinned)) continue;
      const text = block(tree, node, PINNED);
      if (used + text.length > PINNED && out.length) break;
      out.push(text);
      used += text.length;
    }
    return out.join('\n');
  }

  function skeleton(tree, budget = BUDGET) {
    const lines = [];
    let used = 0;
    const counts = node => {
      const inside = tree.descendants(node);
      const controls = inside.filter(at => at.kind === 'control').length;
      return controls ? ` (${controls} controls)` : '';
    };
    (function walk(nodes, depth) {
      for (const node of nodes) {
        if (used > budget) return;
        if (node.kind === 'region') {
          const line = '  '.repeat(depth) + title(node) + counts(node);
          lines.push(line);
          used += line.length + 1;
          walk(tree.children.get(node.id), depth + 1);
        } else if (node.kind === 'block' && /^h[1-3]$/.test(node.role) && node.text) {
          const line = '  '.repeat(depth) + '#'.repeat(Number(node.role[1])) + ' ' + clip(clean(node.text), 100);
          lines.push(line);
          used += line.length + 1;
        } else if (node.kind === 'block') walk(tree.children.get(node.id), depth);
      }
    })(tree.roots, 0);
    if (used > budget) lines.push('…');
    return lines.join('\n');
  }

  const head = page => `${page.title}\n${page.url}\n`;
  const join = parts => parts.filter(Boolean).join('\n\n') + '\n';

  // The candidates one goal has, as data. The decision-model arm needs
  // the shortlist itself rather than a rendering of it, and this is the
  // seam it uses; the vector arm renders the same list.
  function candidates(tree, query, limit = 8) {
    const picked = [], hits = search(tree.nodes, query, limit * 3);
    for (const hit of hits) {
      // A rare word like a customer name puts its row far ahead of
      // every other row that merely shares "invoice" and "delete".
      // Padding the list with those costs tokens and invites a misclick.
      if (hit.score < hits[0].score * 0.5) break;
      const node = tree.byId.get(hit.id);
      // A control already carries its row as context, so the row
      // scoring well too shouldn't spend a slot saying it again. Its
      // sibling controls render the same block, so they don't either.
      const near = new Set([node.id, ...tree.ancestors(node).map(at => at.id),
        ...tree.descendants(node).map(at => at.id)]);
      if (picked.some(at => near.has(at.id) ||
        (node.kind === 'control' && at.kind === 'control' && at.parent === node.parent))) continue;
      picked.push({ id: node.id, kind: node.kind, parent: node.parent,
        score: hit.score, block: block(tree, node, 900) });
      if (picked.length >= limit) break;
    }
    return picked;
  }

  // What a read returns. `page` also carries `full`, today's rendering,
  // which still wins whenever the page is small or the model asks.
  function read(page, args = []) {
    const tree = index(page.nodes);
    if (args.length === 1 && args[0] === 'full') return page.full;
    if (args.length === 1 && tree.byId.has(args[0])) {
      const node = tree.byId.get(args[0]);
      return join([head(page), pinned(tree), block(tree, node, BUDGET * 2)]);
    }
    if (page.full.length <= SMALL) return page.full;
    if (!args.length)
      return join([head(page), pinned(tree), skeleton(tree),
        'This page is large, so that was its outline. Read with a goal, as in m.browser read \'checkout payment\', or read a region by its r-number, or read full.']);
    const shortlist = shortlists(page, args);
    if (shortlist.text) return shortlist.text;
    const blocks = [], shown = new Set();
    let used = shortlist.pinned.length;
    for (const { candidates: found } of shortlist.queries)
      for (const at of found) {
        if (shown.has(at.id) || used + at.block.length > BUDGET) continue;
        shown.add(at.id);
        blocks.push(at.block);
        used += at.block.length + 2;
      }
    return join([head(page), shortlist.pinned, ...blocks]);
  }

  // Goal reads as data, for an arm that wants to choose before it
  // renders. A `text` here means there's nothing to choose between: the
  // page was small, or nothing matched and the skeleton is the honest
  // answer rather than an empty one.
  function shortlists(page, queries) {
    const tree = index(page.nodes);
    if (page.full.length <= SMALL) return { text: page.full };
    const found = queries.map(query => ({ query, candidates: candidates(tree, query) }));
    if (found.every(at => !at.candidates.length))
      return { text: join([head(page), pinned(tree), skeleton(tree),
        `Nothing on the page matched ${queries.map(q => JSON.stringify(q)).join(' or ')}, so that was its outline. Try other words, or read full.`]) };
    return { title: page.title, url: page.url, pinned: pinned(tree), queries: found };
  }

  // -- What changed ---------------------------------------------------------

  const fingerprint = node => [node.kind, node.role, node.name, node.text, node.label].join('\0');
  const summary = node => node.kind === 'control' ? node.label
    : title(node) + (node.text ? ' ' + clip(clean(node.text), 160) : '');

  // The difference between two snapshots of the same page. Controls and
  // pinned nodes matter most, so they come first and the cap falls on
  // text that merely moved.
  function diff(before, after) {
    const old = new Map(before.nodes.map(node => [node.id, node]));
    const now = new Map(after.nodes.map(node => [node.id, node]));
    const lines = { added: [], changed: [], removed: [] };
    for (const node of after.nodes) {
      const was = old.get(node.id);
      if (!was) lines.added.push(node);
      else if (fingerprint(was) !== fingerprint(node)) lines.changed.push(node);
    }
    for (const node of before.nodes) if (!now.has(node.id)) lines.removed.push(node);
    if (!lines.added.length && !lines.changed.length && !lines.removed.length)
      return join([head(after), 'Nothing on the page changed since you last looked.']);
    const rank = node => node.pinned ? 0 : node.kind === 'control' ? 1 : node.kind === 'region' ? 3 : 2;
    const parts = [head(after)];
    let used = 0;
    for (const [verb, nodes] of [['appeared', lines.added], ['changed', lines.changed], ['went away', lines.removed]]) {
      if (!nodes.length) continue;
      const shown = [...nodes].sort((a, b) => rank(a) - rank(b) || a.order - b.order);
      const out = [];
      for (const node of shown) {
        const line = '  ' + summary(node);
        if (used + line.length > BUDGET) break;
        out.push(line);
        used += line.length + 1;
      }
      if (out.length < shown.length) out.push(`  … and ${shown.length - out.length} more`);
      parts.push(`${verb}:\n${out.join('\n')}`);
    }
    return join(parts);
  }

  return { SMALL, BUDGET, tokens, index, prepare, search, read, shortlists, skeleton: page => skeleton(index(page.nodes)), diff };
})();

if (typeof module !== 'undefined') module.exports = cinnamonTree;
