"""Visible playback of a local E2E workflow. Never used for benchmarks."""
import argparse
import base64
import json
from pathlib import Path
import math
import time

from .suite import Browser, CASES, site, trial
from .trusted import execute

# CDP moves Chromium's pointer, not the desktop cursor. Draw the position of
# the real mouse events in a pointer-transparent layer above the fixture.
POINTER = '''(() => {
  const host = document.createElement('div');
  host.style.cssText = 'position:fixed;left:0;top:0;z-index:2147483647;pointer-events:none';
  const root = host.attachShadow({mode:'closed'});
  root.innerHTML = `<style>
    svg {position:absolute;left:-10px;top:-10px;filter:drop-shadow(0 2px 2px #0006)}
    circle {fill:#13bcff;opacity:.28}
  </style><svg width="48" height="48" viewBox="0 0 48 48">
    <circle cx="16" cy="16" r="16"/>
    <path d="M10 10 L12 37 L19 30 L25 42 L31 39 L25 27 L36 26 Z"
      fill="#102638" stroke="white" stroke-width="2"/></svg>`;
  document.documentElement.append(host);
  const arrow = root.querySelector('svg');
  addEventListener('mousemove', e => {
    arrow.style.transform = `translate(${e.clientX}px,${e.clientY}px)`;
  }, true);
  addEventListener('mousedown', () => root.querySelector('circle').style.opacity = '.95', true);
  addEventListener('mouseup', () => root.querySelector('circle').style.opacity = '.28', true);
  return [innerWidth * .48, innerHeight * .64];
})()'''


class Presentation:
    def __init__(self, page):
        self.x, self.y = page.evaluate(POINTER)
        self.point(page, self.x, self.y)

    def point(self, page, x, y):
        page.send('Input.dispatchMouseEvent', {'type': 'mouseMoved', 'x': x, 'y': y})

    def move(self, page, target):
        dx, dy = target['x'] - self.x, target['y'] - self.y
        distance = math.hypot(dx, dy)
        duration = .32 + min(distance / 1100, .55)
        start = time.monotonic()
        while True:
            t = min(1., (time.monotonic() - start) / duration)
            u = t * t * (3 - 2 * t)
            arc = .32 * u * (1 - u)
            self.point(page, self.x + u * dx - arc * dy, self.y + u * dy + arc * dx)
            if t == 1:
                break
            time.sleep(.015)
        self.x, self.y = target['x'], target['y']
        time.sleep(.23)

    def hold(self):
        time.sleep(.105)

    def type_text(self, page, value):
        for char in value:
            if char.isascii() and char.isalpha():
                code = 'Key' + char.upper()
            else:
                code = {' ': 'Space', '@': 'Digit2', '.': 'Period'}.get(char, '')
            key = {'key': char, 'code': code, 'modifiers': int(char.isupper() or char == '@') * 8}
            page.send('Input.dispatchKeyEvent', {**key, 'type': 'keyDown', 'text': char})
            time.sleep(.045)
            page.send('Input.dispatchKeyEvent', {**key, 'type': 'keyUp'})
            time.sleep(.19 if char in ' @.' else .10 if char.isupper() else .064)


def storefront(page):
    assets = Path(__file__).parent
    pack = base64.b64encode((assets / "pack.svg").read_bytes()).decode()
    html = (assets / "storefront.html").read_text().replace("PACK_SRC", "data:image/svg+xml;base64," + pack)
    script = (assets / "storefront.js").read_text()
    page.evaluate(f"({script})({json.dumps(html)})")


def drive(page, steps):
    page.send('Page.bringToFront')
    presentation = Presentation(page)
    time.sleep(1.25)
    for step in steps:
        execute(page, [step], presentation=presentation, timeout=5000)
        time.sleep(.55)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('task', choices=CASES, nargs='?', default='shop')
    task = parser.parse_args().task
    with site() as port, Browser(headed=True) as browser, browser.page() as page:
        def show(page, steps):
            if task == 'shop':
                storefront(page)
            drive(page, steps)
        trial(page, port, task, 'demo', show)
        page.evaluate('document.querySelector("[role=status]").scrollIntoView({behavior:"smooth"})')
        print('Verified:', CASES[task][1], flush=True)
        time.sleep(3)


if __name__ == '__main__':
    main()
