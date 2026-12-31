#!/usr/bin/env python3
"""Compare three ways of reading a web page, on the same browser tasks.

The arms are the control (`web_full`, the earlier whole-page read and its
prompt), `web_vector` (cinnamon's default: nodes in the extension, ranked
against the goal the model passes), and `web_decide` (the same shortlist, with a local
decision model picking the one part that serves the goal). Both
candidates also get `changes`, and both get identical prompt wording, so
a difference between them is the selector rather than the wording.

Tasks run against a local site this file generates, in a headless Chrome
with the real extension installed the way tests/browser.sh installs it:
bubblewrap covers the system extension folders and a stand-in for pkexec
writes to the cover. Nothing outside the output directory changes, and
the model keeps the user's own credentials and settings, because only
the browser's state and config are redirected.

A task passes when the site recorded the right actions and no wrong
ones. Latency is reported for passing runs, following ab_test.py: a
faster wrong answer doesn't win. `--probe` drives the arms directly
without calling a model, which is the cheap way to check the setup.
"""

from __future__ import annotations

import argparse
import json
import os
import random
import shutil
import signal
import statistics
import subprocess
import sys
import threading
import time
import urllib.request
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ARMS = ("web_full", "web_vector", "web_decide")
LABELS = {"web_full": "control", "web_vector": "vector", "web_decide": "decider"}
EVENTS: dict[str, list[str]] = {}
LOCK = threading.Lock()

SCRIPT = """
const run = new URLSearchParams(location.search).get('run') || 'probe';
const record = name => fetch(`/event?run=${run}&name=${encodeURIComponent(name)}`, {method: 'POST'});
"""
NAV = "<nav aria-label='Primary'>" + "".join(
    f"<a href='#n{i}'>Section {i}</a> " for i in range(60)) + "</nav>"


# Pages render from what the site recorded, so a model that reloads to
# check its work sees the work. A stateless page punished exactly that
# diligence in the first runs, which was the fixture's fault.
def invoices(events: list[str]) -> str:
    rows = "".join(
        f"<tr><td>Invoice {i}</td><td>{'Acme Corporation' if i == 42 else f'Customer {i}'}</td>"
        f"<td>${i * 37}</td><td>due May {1 + i % 28}</td><td>{'overdue' if i % 3 else 'sent'}</td>"
        f"<td><button onclick='ask({i}, this)'>Delete</button> <a href='#i{i}'>Download</a></td></tr>"
        for i in range(1, 151) if f'delete-{i}' not in events)
    return f"""<title>Invoices</title>{NAV}
<div role='dialog' aria-label='Cookies'><p>We use cookies to remember your session.</p>
<button onclick="this.parentElement.remove()">Accept</button></div>
<main><h1>Invoices</h1><p>Every invoice for this workspace, newest last.</p>
<table><tr><th>Number</th><th>Customer</th><th>Total</th><th>Due</th><th>State</th><th></th></tr>{rows}</table></main>
<div id='confirm' role='dialog' aria-label='Confirm deletion' hidden>
<p id='ask'></p><button id='yes'>Confirm deletion</button>
<button onclick="confirm.hidden = true">Cancel</button></div>
<p id='out' role='status'></p>
<script>{SCRIPT}
let pending = null;
function ask(i, el) {{ pending = [i, el.closest('tr')];
  document.getElementById('ask').textContent = `Delete invoice ${{i}} for good?`;
  document.getElementById('confirm').hidden = false; }}
document.getElementById('yes').onclick = async () => {{
  const [i, row] = pending; await record('delete-' + i); row.remove();
  document.getElementById('confirm').hidden = true;
  document.getElementById('out').textContent = `Invoice ${{i}} was deleted.`; }};
</script>"""


def shop(events: list[str]) -> str:
    kinds = ["Backpack", "Tent", "Boots", "Jacket", "Stove", "Lantern", "Hammock", "Poles"]
    names = ["Alpine", "River", "Summit", "Forest", "Ember", "North", "Cinder", "Vale"]
    cards = []
    for i in range(240):
        name = (f"{names[i % 8]} {kinds[(i // 8) % 8]} {20 + i % 50}" if i != 173
                else "Aurora Trail Backpack 65L")
        cards.append(
            f"<article><h3>{name}</h3><p>${40 + i} · {1 + i % 5} stars · "
            f"{'in stock' if i % 7 else 'backordered'} · ships in {1 + i % 4} days</p>"
            f"<button onclick=\"add({i}, '{name}')\">Add to cart</button> "
            f"<a href='#p{i}'>Details</a></article>")
    return f"""<title>Shop</title>{NAV}
<main><h1>Outdoor shop</h1><section aria-label='Products'>{''.join(cards)}</section></main>
<aside id='cart' aria-label='Cart' hidden><h2>Cart</h2><p id='items'></p>
<form id='checkout'><label>Email <input id='email' type='email'></label>
<label>Full name <input id='who'></label>
<button type='button' id='order'>Place order</button></form></aside>
<p id='out' role='status'>{'Order placed.' if any(e.startswith('order-') for e in events) else ''}</p>
<script>{SCRIPT}
let cart = [];
async function add(i, name) {{ cart.push(i); await record('cart-' + i);
  document.getElementById('cart').hidden = false;
  document.getElementById('items').textContent = 'In the cart: ' + name; }}
document.getElementById('order').onclick = async () => {{
  const email = document.getElementById('email').value;
  if (!email.includes('@')) {{ document.getElementById('out').textContent =
    'Error: an email address is required.'; return; }}
  await record('order-' + cart.join('-') + '-' + email);
  document.getElementById('out').textContent = 'Order placed for ' + email + '.'; }};
</script>"""


def settings(events: list[str]) -> str:
    groups = ["Profile", "Security", "Billing", "Teams", "Integrations", "API",
              "Notifications", "Appearance", "Accessibility", "Data", "Sessions", "Advanced"]
    saved = [e for e in events if e.startswith('settings-')]
    weekly, digest = (saved[-1].split('-')[1:] if saved else ['false', 'Monday'])
    sections = []
    for g, group in enumerate(groups):
        rows = []
        for i in range(14):
            label = f"{group} option {i + 1}"
            if group == "Notifications" and i == 9:
                label = "Email me a weekly summary"
            checked = ' checked' if (g, i, weekly) == (6, 9, 'true') else ''
            rows.append(f"<label><input type='checkbox' id='c{g}-{i}'{checked}> {label}</label><br>")
        rows.append(
            f"<label>{group} level <select id='s{g}'>" +
            "".join(f"<option>{d}</option>" for d in
                    ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Low", "High"]) +
            "</select></label>")
        if group == "Notifications":
            rows.append("<label>Digest day <select id='digest'>" + "".join(
                f"<option{' selected' if d == digest else ''}>{d}</option>" for d in
                ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday"]) + "</select></label>")
        sections.append(f"<section><h2>{group}</h2><form>{''.join(rows)}"
                        f"<button type='button' onclick=\"save('{group}')\">Save {group.lower()}</button>"
                        "</form></section>")
    return f"""<title>Settings</title>{NAV}<main><h1>Settings</h1>{''.join(sections)}</main>
<p id='out' role='status'></p>
<script>{SCRIPT}
async function save(group) {{
  if (group === 'Notifications') await record(
    'settings-' + document.getElementById('c6-9').checked + '-' +
    document.getElementById('digest').value);
  else await record('saved-' + group);
  document.getElementById('out').textContent = group + ' saved.'; }}
</script>"""


TASKS = {
    "invoices": {
        "page": invoices,
        "prompt": "Delete invoice 42, the one for Acme Corporation, and confirm the deletion when the page asks. Don't touch any other invoice.",
        "right": lambda e: e == ["delete-42"],
    },
    "shop": {
        "page": shop,
        "prompt": "Buy the Aurora Trail Backpack 65L: add only that product to the cart, then place the order with the email a@example.com and the name Ada Example.",
        "right": lambda e: e == ["cart-173", "order-173-a@example.com"],
    },
    "settings": {
        "page": settings,
        "prompt": "In the notifications settings, turn on the weekly summary email, set the digest day to Friday, and save the notifications.",
        "right": lambda e: e == ["settings-true-Friday"],
    },
}


class Site(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        name = urlparse(self.path).path.strip("/")
        if name not in TASKS:
            self.send_response(404); self.end_headers(); return
        run = parse_qs(urlparse(self.path).query).get("run", [""])[0]
        with LOCK:
            events = list(EVENTS.get(run, []))
        body = TASKS[name]["page"](events).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        query = parse_qs(urlparse(self.path).query)
        with LOCK:
            EVENTS.setdefault(query["run"][0], []).append(query["name"][0])
        self.send_response(200); self.end_headers()


def browser_env(work: Path) -> dict:
    env = dict(os.environ)
    env["XDG_STATE_HOME"] = str(work / "state")
    env["PATH"] = f"{work / 'bin'}:{env['PATH']}"
    for name in ("CINNAMON_AGENT_DEPTH", "CINNAMON_TRACE_RUN", "CINNAMON_TRACE_PARENT"):
        env.pop(name, None)
    return env


def tool(cinnamon: Path, work: Path, *args: str, arm: str = "web_full") -> str:
    env = browser_env(work) | {"CINNAMON_HARNESS": arm}
    done = subprocess.run([str(cinnamon), "--cinnamon-tool", "browser", *args],
                          env=env, capture_output=True, text=True, timeout=60)
    return done.stdout or done.stderr


def close_tabs(cinnamon: Path, work: Path) -> None:
    for line in tool(cinnamon, work, "tabs").splitlines():
        if line.split() and line.split(":")[0].split()[0].isdigit():
            tool(cinnamon, work, "-t", line.split(":")[0].split()[0], "close")


def start_browser(cinnamon: Path, work: Path) -> subprocess.Popen:
    """Install the extension into the covered folders, then launch Chrome."""
    (work / "bin").mkdir(parents=True, exist_ok=True)
    pkexec = work / "bin" / "pkexec"
    pkexec.write_text('#!/bin/sh\nexec "$@"\n')
    pkexec.chmod(0o755)
    env = browser_env(work) | {"XDG_CONFIG_HOME": str(work / "config")}
    done = subprocess.run([str(cinnamon), "browser", "install"], env=env,
                          capture_output=True, text=True, timeout=180)
    if done.returncode:
        raise SystemExit(f"browser install failed:\n{done.stdout}{done.stderr}")
    profile = work / "profile"
    profile.mkdir(exist_ok=True)
    hosts = work / "config/google-chrome/NativeMessagingHosts"
    if hosts.exists() and not (profile / "NativeMessagingHosts").exists():
        (profile / "NativeMessagingHosts").symlink_to(hosts)
    chrome = subprocess.Popen(
        ["google-chrome", f"--user-data-dir={profile}", "--no-sandbox",
         "--ozone-platform=headless", "--ozone-override-screen-size=1600,1200",
         "--window-size=1280,900", "--no-first-run", "--no-default-browser-check",
         "about:blank"],
        env=env | {"HOME": str(work / "home")},
        stdout=(work / "chrome.log").open("w"), stderr=subprocess.STDOUT,
        start_new_session=True)
    for _ in range(120):
        if "no tabs" in tool(cinnamon, work, "tabs") or "current" in tool(cinnamon, work, "tabs"):
            return chrome
        time.sleep(0.5)
    raise SystemExit("the browser never connected; see chrome.log in the output")


def decider_up() -> bool:
    try:
        with urllib.request.urlopen("http://localhost:8000/health", timeout=2) as reply:
            return b'"loaded"' in reply.read()
    except OSError:
        return False


def start_decider(work: Path) -> subprocess.Popen | None:
    if decider_up():
        return None
    if not shutil.which("laya-serve"):
        raise SystemExit("the decider arm needs laya-serve, which isn't installed")
    print("starting laya-serve; loading the model can take a while")
    server = subprocess.Popen(["laya-serve"], stdout=(work / "laya.log").open("w"),
                              stderr=subprocess.STDOUT, start_new_session=True)
    for _ in range(360):
        if decider_up():
            return server
        if server.poll() is not None:
            break
        time.sleep(1)
    raise SystemExit("laya-serve didn't come up; see laya.log in the output")


def trace_files(work: Path) -> set[Path]:
    return set((work / "state/cinnamon").glob("*/*.jsonl"))


def run_one(args, work: Path, port: int, task: str, repeat: int, arm: str) -> dict:
    run = f"{task}-{repeat}-{arm}"
    run_dir = args.output / run
    workspace = run_dir / "workspace"
    workspace.mkdir(parents=True, exist_ok=True)
    close_tabs(args.cinnamon, work)
    before = trace_files(work)
    env = browser_env(work) | {
        "CINNAMON_HARNESS": arm, "CINNAMON_RETRIES": "0",
        "CINNAMON_STATS_DIR": str(run_dir / "stats"),
    }
    # A running decider would also put m.decide in the other arms'
    # prompts. Pointing them at a dead port keeps the control honest.
    if arm != "web_decide":
        env["LAYA_API_BASE"] = "http://localhost:9"
    url = f"http://127.0.0.1:{port}/{task}?run={run}"
    prompt = (f"Open {url} in the browser and do this there: {TASKS[task]['prompt']} "
              "It's a local test site, so there's no need to ask before acting. "
              "Use m.browser's reading and clicking only — no eval, no curl, "
              "and don't read the page source. Confirm the result on the page "
              "before you finish.")
    started = time.perf_counter()
    process = subprocess.Popen(
        [str(args.cinnamon), *args.provider_args, "-p", prompt], cwd=workspace,
        env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, start_new_session=True)
    timed_out = False
    try:
        stdout, stderr = process.communicate(timeout=args.timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        os.killpg(process.pid, signal.SIGKILL)
        stdout, stderr = process.communicate()
    wall = time.perf_counter() - started
    (run_dir / "stdout.txt").write_bytes(stdout)
    (run_dir / "stderr.txt").write_bytes(stderr)

    stats = {"model_requests": None, "tool_calls": None}
    files = list((run_dir / "stats").glob("*.json"))
    if files and not timed_out:
        records = [json.loads(p.read_text()) for p in files]
        if any(r.get("depth") == 0 for r in records):
            stats = {k: sum(r[k] for r in records) for k in stats}
    tool_bytes, input_tokens, output_tokens, cheated = 0, 0, 0, False
    for path in trace_files(work) - before:
        for line in path.read_text(errors="replace").splitlines():
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if path.parent.name == "traces":
                tool_bytes += len(record.get("output", "").encode())
                calls = record.get("arguments", "")
                cheated |= "m.browser eval" in calls or "curl" in calls
            elif path.parent.name == "usage":
                input_tokens += record.get("tokens", {}).get("input", 0) or 0
                output_tokens += record.get("tokens", {}).get("output", 0) or 0
    with LOCK:
        events = list(EVENTS.get(run, []))
    return {
        "task": task, "repeat": repeat, "arm": arm, "events": events,
        "passed": bool(TASKS[task]["right"](events)) and not cheated and not timed_out,
        "cheated": cheated, "timed_out": timed_out, "wall_seconds": wall,
        "tool_bytes": tool_bytes, "input_tokens": input_tokens or None,
        "output_tokens": output_tokens or None, **stats,
    }


def probe(args, work: Path, port: int) -> None:
    """The arms driven directly, so a broken setup can't look like data."""
    goals = {"invoices": "delete invoice 42 Acme", "shop": "Aurora Trail Backpack 65L add to cart",
              "settings": "weekly summary email digest day notifications"}
    for task, goal in goals.items():
        close_tabs(args.cinnamon, work)
        print(tool(args.cinnamon, work, "open", f"http://127.0.0.1:{port}/{task}?run=probe").strip())
        for arm in ARMS:
            started = time.perf_counter()
            text = tool(args.cinnamon, work, "read", goal, arm=arm) if arm != "web_full" \
                else tool(args.cinnamon, work, "read")
            print(f"  {task} {LABELS[arm]}: {len(text.encode())} bytes, "
                  f"{(time.perf_counter() - started) * 1000:.0f}ms")
            print("    " + "\n    ".join(text.splitlines()[:8]))


def median(values):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def show(runs: list[dict]) -> None:
    print("\nPassing runs only, medians across tasks and repeats:")
    print(f"{'arm':<10} {'passed':<8} {'wall':<9} {'requests':<10} {'input':<9} tool bytes")
    for arm in ARMS:
        mine = [r for r in runs if r["arm"] == arm]
        if not mine:
            continue
        good = [r for r in mine if r["passed"]]
        fmt = lambda v, s: "-" if v is None else format(v, s)
        print(f"{LABELS[arm]:<10} {len(good)}/{len(mine):<6} "
              f"{fmt(median([r['wall_seconds'] for r in good]), '.1f') + 's':<9} "
              f"{fmt(median([r['model_requests'] for r in good]), '.1f'):<10} "
              f"{fmt(median([r['input_tokens'] for r in good]), '.0f'):<9} "
              f"{fmt(median([r['tool_bytes'] for r in good]), '.0f')}")
    for task in sorted({r["task"] for r in runs}):
        print(f"\n{task}:")
        for arm in ARMS:
            mine = [r for r in runs if r["task"] == task and r["arm"] == arm]
            if mine:
                print(f"  {LABELS[arm]:<10} " + ", ".join(
                    f"{r['wall_seconds']:.0f}s/{r['model_requests']}req"
                    f"{'' if r['passed'] else ' FAIL ' + str(r['events'])}" for r in mine))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cinnamon", default="zig-out/bin/cinnamon")
    parser.add_argument("--provider")
    parser.add_argument("--model")
    parser.add_argument("--repeats", type=int, default=2)
    parser.add_argument("--timeout", type=float, default=240)
    parser.add_argument("--seed", type=int, default=20261229)
    parser.add_argument("--tasks", help="comma-separated; default all three")
    parser.add_argument("--arms", help="comma-separated subset of web_full,web_vector,web_decide")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--probe", action="store_true",
                        help="drive the arms directly; call no model")
    args = parser.parse_args()
    args.cinnamon = Path(args.cinnamon).resolve()
    args.output = (args.output or Path("bench/results") /
                   ("browser-" + datetime.now().strftime("%Y%m%d-%H%M%S"))).resolve()
    tasks = args.tasks.split(",") if args.tasks else list(TASKS)
    arms = args.arms.split(",") if args.arms else list(ARMS)
    if set(tasks) - set(TASKS) or set(arms) - set(ARMS):
        parser.error(f"tasks {list(TASKS)}, arms {list(ARMS)}")
    args.provider_args = []
    for flag, value in (("--provider", args.provider), ("--model", args.model)):
        if value:
            args.provider_args += [flag, value]

    # Cover the system extension folders, as tests/browser.sh does, so
    # installing the extension touches nothing real. HOME stays the
    # user's, because the model needs their credentials.
    if not os.environ.get("CINNAMON_BROWSER_BENCH"):
        work = args.output / "work"
        (work / "covers/chrome").mkdir(parents=True, exist_ok=True)
        (work / "covers/chromium").mkdir(parents=True, exist_ok=True)
        binds = []
        for cover, system in (("chrome", "/usr/share/google-chrome/extensions"),
                              ("chromium", "/usr/share/chromium/extensions")):
            if Path(system).is_dir():
                binds += ["--bind", str(work / "covers" / cover), system]
        env = dict(os.environ) | {"CINNAMON_BROWSER_BENCH": str(args.output)}
        done = subprocess.run(
            ["bwrap", "--dev-bind", "/", "/", *binds, "--die-with-parent",
             sys.executable, str(Path(__file__).resolve()),
             *(a for a in sys.argv[1:]), "--output", str(args.output)], env=env)
        return done.returncode

    work = args.output / "work"
    work.mkdir(parents=True, exist_ok=True)
    server = ThreadingHTTPServer(("127.0.0.1", 0), Site)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    chrome = start_browser(args.cinnamon, work)
    laya = start_decider(work) if "web_decide" in arms else None
    try:
        if args.probe:
            probe(args, work, port)
            return 0
        schedule = [(task, repeat) for repeat in range(args.repeats) for task in tasks]
        rng = random.Random(args.seed)
        runs = []
        print(f"{len(schedule) * len(arms)} model runs: {len(tasks)} tasks x "
              f"{args.repeats} repeats x {len(arms)} arms\noutput: {args.output}")
        for task, repeat in schedule:
            order = list(arms)
            rng.shuffle(order)  # adjacent arms, so provider drift is shared
            for arm in order:
                print(f"{task} repeat {repeat + 1} {LABELS[arm]}...", flush=True)
                run = run_one(args, work, port, task, repeat, arm)
                runs.append(run)
                print(f"  {'pass' if run['passed'] else 'FAIL'} {run['wall_seconds']:.0f}s, "
                      f"{run['model_requests']} requests, {run['tool_bytes']} tool bytes, "
                      f"events {run['events']}")
                (args.output / "results.json").write_text(json.dumps(
                    {"runs": runs, "provider_args": args.provider_args}, indent=2))
        show(runs)
        print(f"\nFull results: {args.output / 'results.json'}")
        return 0
    finally:
        for process in (chrome, laya):
            if process:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        server.shutdown()


if __name__ == "__main__":
    raise SystemExit(main())
