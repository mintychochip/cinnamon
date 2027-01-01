// The index is a script rather than JSON so search also works from file://.
const box = document.querySelector("search");
const input = box.querySelector("input");
const list = box.querySelector(".results");
let loading;
let picked = 0;

box.hidden = false;

function load() {
  return loading ??= new Promise((done, fail) => {
    const script = document.createElement("script");
    script.src = "index.js";
    script.onload = done;
    script.onerror = () => { loading = undefined; fail(); };
    document.head.append(script);
  });
}

function find(words) {
  const hits = [];
  for (const [page, title, url, text] of window.cinnamonIndex) {
    const name = title.toLowerCase(), parent = page.toLowerCase(), body = text.toLowerCase();
    let score = 0;
    for (const word of words) {
      const bare = name.replace(/^\//, "");
      const here = bare === word.replace(/^\//, "") ? 20 : name.includes(word) ? 10 : parent.includes(word) ? 4 : body.includes(word) ? 1 : 0;
      if (!here) { score = 0; break; }
      score += here;
    }
    if (score) hits.push({ page, title, url, text, score });
  }
  return hits.sort((a, b) => b.score - a.score).slice(0, 12);
}

// Text nodes only, so nothing in the index is ever parsed as HTML.
function excerpt(text, words) {
  const p = document.createElement("p");
  const lower = text.toLowerCase();
  const at = words.map(w => lower.indexOf(w)).filter(i => i >= 0).sort((a, b) => a - b)[0] ?? 0;
  const start = at < 50 ? 0 : text.indexOf(" ", at - 50) + 1;
  const part = (start ? "… " : "") + text.slice(start, start + 140) + (text.length > start + 140 ? " …" : "");
  const pattern = words.map(w => w.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|");
  part.split(new RegExp(`(${pattern})`, "i")).forEach((piece, i) => {
    if (i % 2) p.append(Object.assign(document.createElement("mark"), { textContent: piece }));
    else p.append(piece);
  });
  return p;
}

function pick(next) {
  const links = list.querySelectorAll("a");
  if (!links.length) return;
  links[picked]?.classList.remove("on");
  picked = (next + links.length) % links.length;
  links[picked].classList.add("on");
  links[picked].scrollIntoView({ block: "nearest" });
}

function none(text) {
  list.replaceChildren(Object.assign(document.createElement("p"), { className: "none", textContent: text }));
}

async function show() {
  const words = input.value.toLowerCase().split(/\s+/).filter(Boolean);
  list.hidden = !words.length;
  if (!words.length) {
    list.replaceChildren();
    return;
  }
  const typed = input.value;
  try { await load(); } catch { none("Couldn't load the search index."); return; }
  if (typed !== input.value) return;
  const hits = find(words);
  if (!hits.length) { none(`Nothing matches “${typed.trim()}”.`); return; }
  list.replaceChildren(...hits.map(hit => {
    const a = document.createElement("a");
    a.href = hit.url;
    a.append(Object.assign(document.createElement("b"), { textContent: hit.title }));
    if (hit.page !== hit.title) a.append(Object.assign(document.createElement("span"), { textContent: hit.page }));
    if (hit.text) a.append(excerpt(hit.text, words));
    return a;
  }));
  picked = 0;
  pick(0);
}

function close() { list.hidden = true; }

input.addEventListener("focus", () => { load().catch(() => {}); show(); });
input.addEventListener("input", show);
input.addEventListener("keydown", event => {
  if (list.hidden && event.key !== "Escape") return;
  if (event.key === "ArrowDown") pick(picked + 1);
  else if (event.key === "ArrowUp") pick(picked - 1);
  else if (event.key === "Enter") list.querySelector("a.on")?.click();
  else if (event.key === "Escape") { input.value = ""; close(); input.blur(); }
  else return;
  event.preventDefault();
});
list.addEventListener("click", event => { if (event.target.closest("a")) close(); });
document.addEventListener("click", event => { if (!box.contains(event.target)) close(); });
document.addEventListener("keydown", event => {
  if (event.key !== "/" || event.ctrlKey || event.metaKey || event.altKey) return;
  if (event.target.closest("input, textarea, [contenteditable]")) return;
  event.preventDefault();
  input.focus();
});
