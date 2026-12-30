# Cinnamon internal browser E2E

Run from the repository root with Python 3.11+, `websocket-client` and a
local Chrome or Chromium executable (`google-chrome` by default; set
`CINNAMON_CHROME` to override). The standalone suite needs neither the
Playwright driver nor a model provider, extension installation or login.

```sh
python3 -m pip install websocket-client
zig build test-browser
# Or directly, without Zig:
PYTHONPATH=tests python3 -B -m cinnamon_e2e.suite
```

This is a Chromium driver for controlled local test pages, not a browser
sandbox. Run as an ordinary user. A fresh temporary profile is used on each
launch. `Browser.page()` creates an isolated context with its own CDP
socket. Parallel workers should each own a page.

For fast fixture execution the default launch removes display frame pacing
and runs all compositor stages before drawing. Chromium still produces real
frames and dispatches trusted input. This can increase CPU use and change
the relationship between animation frames and wall time. Use `Browser(paced=True)`
for applications that depend on normal refresh timing or for visual tests.
The benchmark passes the same frame flags to both Chromium drivers.

```python
from cinnamon_e2e import Step
from cinnamon_e2e.transport import Browser
from cinnamon_e2e.trusted import execute

with Browser() as browser, browser.page() as page:
    page.goto('data:text/html,<button onclick="this.textContent=\'Saved\'">Save</button>')
    execute(page, [Step('click', 'Save')], diagnostics='bench/results/example')
    assert page.evaluate('document.querySelector("button").textContent') == 'Saved'
```

## Watch a local checkout

Run `PYTHONPATH=tests python3 -B -m cinnamon_e2e.demo shop` from a graphical
session. Substitute `settings` or `invoices` for the other local fixtures.
The demo draws a pointer at browser mouse-event coordinates, scrolls smoothly,
clicks into fields and types the fixture text one key at a time. It does not
move the system cursor. Playback delays are excluded from benchmark mode.

To save a 1080p MP4, install FFmpeg with libx264 and run:

```sh
PYTHONPATH=tests python3 -B -m cinnamon_e2e.record bench/results/session/checkout-hd.mp4
```

The shop demo and recorder present a single product instead of the long
catalog. They reuse the local controls, click handlers, server and order
checks. The benchmark still uses the full catalog. Chromium supplies frames
on changes; the encoder preserves pauses using frame timestamps at 30 fps.

## Execution contract

- Describe a step as `Step(action, name, context='', value='')`. The API
  accepts explicit actions, not arbitrary natural-language plans. A context
  is a phrase in the nearest table row, article, list item, dialog, section
  or form. A unique normalized label and matching context are mandatory.
- `engine.js` builds sparse term vectors using the extension's `tree.js`.
  It lazily caches prepared vectors and decisions per action/context mode.
  A mutation observer invalidates snapshots; changed labels are projected
  again, while unchanged controls reuse their projections. Membership,
  visibility, context and term frequencies are rebuilt on demand. Missing
  or disabled controls wait for changes; ambiguity fails immediately.
- `train.js` fits logistic regression on the square root of the relative
  top-two score gap. The top hit must agree with the unique eligible target,
  beat the runner-up by over 5%, and have confidence at least 0.5. This
  estimates ranking confidence, **not** whether a workflow will succeed.
  Rebuild `model.js` with `node tests/cinnamon_e2e/train.js`. The validation
  fixtures are held-out DOM projections, not live production data. The
  model alone accepted one missing label in validation; do not remove the
  exact eligibility gate.
- `trusted.execute` installs the policy in an isolated JS world. Pointer
  actions scroll, check bounds across separate frames, wait for active
  target and ancestor animations, hit-test the center and verify receipt of
  a trusted click. A continuously animating ancestor can cause a timeout. CDP supplies mouse, text or keyboard
  input. Verification runs before the next target lookup in the same
  renderer call. The final result is verified before returning. The driver
  never retries a dispatched action. Pass `diagnostics=...` for a method trace and PNG on failure.
  Assert application effects separately. The suite checks UI state, ordered
  server events and HTTP responses.
- Supported: single-document native buttons, checkboxes, text/email fields,
  textareas and single selects reachable with one Home/End/arrow keystroke.
  Other selects fail rather than emitting intermediate changes. Simple
  labels only; no shadow roots, iframes, cross-document steps, full ARIA
  name algorithm or general CSS-only state tracking. This replaces the
  Playwright dependency for these workflows, not for general browser tests.

## Differential and regression checks

```sh
# Playwright is only needed for comparisons and selector integration tests.
python3 -m pip install playwright
python3 -m playwright install chromium
export PYTHONPATH=tests
python3 -B -m unittest discover -s tests/cinnamon_e2e -t tests
node tests/browser_tree.js
node tests/cinnamon_e2e/test_model.js
zig build test-browser-ab
# Raw milliseconds by round, workflow and arm:
python3 -B -m cinnamon_e2e.benchmark --rounds 20 --json --min-speedup 1.3
# Control: regular display pacing for both engines
python3 -B -m cinnamon_e2e.benchmark --rounds 20 --paced
```

The timing target is opt-in: use an idle worker. It requires a 1.3× ratio
of Playwright to trusted median suite times. The runner loads the same
`bench/browser_ab.py` HTTP fixtures in the same Chromium executable and
viewport in separate Playwright and standalone processes. One warmup per
case and arm is discarded. Each trial gets a fresh document and run ID.
The timer includes targeting, actions, and the same UI assertion, excluding
launch, navigation and event-log inspection. A wrong UI or server event
sequence fails the run. Use multiples of ten rounds to balance positions
in both directions. The suite metric is the median of per-round sums.

- `playwright`: hand-written role, label and scoped locators.
- `ranked`: identical Playwright actions with the custom selector.
- `trusted`: standalone direct CDP execution; the only speedup gate.
- `batch`: vector policy, synthetic events in one evaluation.
- `exact`: same synthetic batch with ranking and model disabled.

The last two arms isolate ranking overhead. They bypass interaction
checks and are **not** substitutes for trusted input. The measurements
are local action latency, not a claim about cold start or arbitrary sites.
