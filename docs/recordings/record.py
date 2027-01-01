#!/usr/bin/env python3
"""Drive a real cinnamon session and render it to GIFs for the README.

Usage: python3 docs/recordings/record.py path/to/cinnamon [--out DIR]

Needs tmux, ffmpeg, Pillow, fontTools and JetBrains Mono Nerd Font (or CINNAMON_FONT).
It calls the model you're signed in to. The project and session history
are temporary; the folder is trusted for the run, then removed again.
"""
import argparse
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tempfile
import time
import unicodedata

from fontTools.ttLib import TTFont
from PIL import Image, ImageDraw, ImageFont

COLS, ROWS, FPS = 96, 30, 12.5
SIZE, CW, CH, PAD = 20, 12, 26, 20
BG, FG = (18, 20, 28), (216, 222, 233)
BASE = [(40, 44, 58), (240, 113, 120), (158, 206, 106), (230, 190, 110), (110, 165, 250),
        (195, 145, 240), (100, 205, 220), (200, 206, 220), (105, 112, 135), (255, 135, 140),
        (180, 225, 130), (250, 210, 135), (140, 188, 255), (215, 170, 255), (130, 225, 238), (240, 243, 250)]

FILES = {
    'pricing.py': '''"""Prices are in cents."""

BULK_QTY = 10
BULK_RATE = 0.10


def line_total(price, qty):
    total = price * qty
    if qty > BULK_QTY:
        total -= int(total * BULK_RATE)
    return total


def cart_total(lines):
    return sum(line_total(price, qty) for price, qty in lines)
''',
    'test_pricing.py': '''import unittest

from pricing import cart_total, line_total


class PricingTest(unittest.TestCase):
    def test_single_item(self):
        self.assertEqual(line_total(250, 1), 250)

    def test_ten_or_more_get_the_bulk_discount(self):
        self.assertEqual(line_total(100, 10), 900)

    def test_cart(self):
        self.assertEqual(cart_total([(100, 10), (250, 2)]), 1400)


if __name__ == "__main__":
    unittest.main()
''',
    'dedupe.py': '''def scan(ids):
    seen = []
    for i in ids:
        if i not in seen:
            seen.append(i)
    return seen


def hashed(ids):
    return list(dict.fromkeys(ids))
''',
    'checkout.py': '''from pricing import cart_total


def checkout(cart, stock, charge):
    if not cart:
        return "empty"
    if any(stock.get(sku, 0) < qty for sku, _, qty in cart):
        return "out of stock"
    total = cart_total([(price, qty) for _, price, qty in cart])
    return "paid" if charge(total) else "declined"
''',
}


class Session:
    def __init__(self, cinnamon, root):
        self.root, self.sock, self.frames = root, f'cinnamon-rec-{os.getpid()}', []
        self.speed = 1.0
        project = root / 'shop'
        project.mkdir()
        for name, text in FILES.items():
            (project / name).write_text(text)
        git = ['git', '-C', str(project), '-c', 'user.name=demo', '-c', 'user.email=demo@example.com']
        subprocess.run([*git, 'init', '-q', '-b', 'main'], check=True)
        subprocess.run([*git, 'add', '.'], check=True)
        subprocess.run([*git, 'commit', '-q', '-m', 'shop'], check=True)
        # A parent cinnamon's task and trace variables must not leak into the demo.
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith('CINNAMON_') and k not in ('TMUX', 'TMUX_PANE', 'TERM_PROGRAM', 'NO_COLOR')
                    or k == 'CINNAMON_CONFIG_DIR'}
        self.env |= {'XDG_STATE_HOME': str(root / 'state'), 'CINNAMON_CHRISTMAS': '0', 'CINNAMON_MOUSE': '0',
                     'COLORTERM': 'truecolor', 'PYTHONDONTWRITEBYTECODE': '1'}
        self.cinnamon, self.project = cinnamon, project
        self.trust('add')
        inner = f'unset TMUX TMUX_PANE TERM_PROGRAM; TERM=xterm-256color exec {shlex.quote(str(cinnamon))}'
        subprocess.run(['tmux', '-L', self.sock, '-f', '/dev/null', 'new-session', '-d', '-s', 'rec',
                        '-x', str(COLS), '-y', str(ROWS), '-c', str(project), 'sh', '-c', inner],
                       env=self.env, check=True)
        self.tmux('set', '-g', 'status', 'off')

    def trust(self, action):
        subprocess.run([self.cinnamon, 'settings', 'trust', action], cwd=self.project, env=self.env,
                       check=True, stdout=subprocess.DEVNULL)

    def tmux(self, *args):
        return subprocess.run(['tmux', '-L', self.sock, *args], check=True, capture_output=True, text=True).stdout

    def grab(self):
        head, _, body = self.tmux('display', '-p', '#{cursor_x} #{cursor_y} #{cursor_flag}', ';',
                                  'capture-pane', '-e', '-N', '-p').partition('\n')
        snap = (tuple(map(int, head.split())), body)
        self.frames.append((time.monotonic(), self.speed, snap))
        return snap

    def hold(self, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            self.grab()
            time.sleep(.04)

    def settle(self, quiet=3.0, limit=300):
        """Wait until the screen stops changing; the spinner moves while a turn runs."""
        start = changed = time.monotonic()
        last = None
        while time.monotonic() - changed < quiet:
            snap = self.grab()
            if snap != last:
                last, changed = snap, time.monotonic()
            if time.monotonic() - start > limit:
                raise TimeoutError(self.text())
            time.sleep(.04)

    def type(self, text, delay=.045):
        for c in text:
            self.tmux('send-keys', '-l', c)
            self.hold(delay)

    def key(self, name, pause=.5):
        self.tmux('send-keys', name)
        self.hold(pause)

    def text(self):
        return self.tmux('capture-pane', '-p')

    def take(self):
        frames, self.frames = self.frames, []
        return frames

    def close(self):
        subprocess.run(['tmux', '-L', self.sock, 'kill-server'], capture_output=True)
        self.trust('remove')


def xterm(n):
    if n < 16:
        return BASE[n]
    if n > 231:
        return (8 + 10 * (n - 232),) * 3
    n -= 16
    return tuple(0 if v == 0 else 55 + 40 * v for v in (n // 36, n // 6 % 6, n % 6))


def sgr(params, st):
    p = [int(x.split(':')[0] or 0) if not x.startswith(('38:', '48:')) else x for x in (params or '0').split(';')]
    i = 0
    while i < len(p):
        n = p[i]
        if isinstance(n, str):
            v = [int(x) for x in n.split(':') if x]
            st['fg' if v[0] == 38 else 'bg'] = xterm(v[2]) if v[1] == 5 else tuple(v[-3:])
        elif n == 0:
            st.clear()
        elif n in (1, 2, 3, 4, 7, 9):
            st[n] = True
        elif n == 22:
            st.pop(1, 0), st.pop(2, 0)
        elif n in (23, 24, 27, 29):
            st.pop(n - 20, 0)
        elif n in (38, 48, 58):
            colour, step = (xterm(p[i + 2]), 2) if p[i + 1] == 5 else (tuple(p[i + 2:i + 5]), 4)
            if n != 58:
                st['fg' if n == 38 else 'bg'] = colour
            i += step
        elif n in (39, 49):
            st.pop('fg' if n == 39 else 'bg', 0)
        elif 30 <= n <= 37 or 90 <= n <= 97:
            st['fg'] = BASE[n - 30 if n < 90 else n - 82]
        elif 40 <= n <= 47 or 100 <= n <= 107:
            st['bg'] = BASE[n - 40 if n < 100 else n - 92]
        i += 1


TOKEN = re.compile(r'\x1b\[([\d;:]*)m|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[^@-~]*[@-~]|\x1b.|[\x0e\x0f]|(.)', re.S)


class Renderer:
    def __init__(self):
        path = os.environ.get('CINNAMON_FONT')
        find = lambda q: subprocess.check_output(['fc-match', '-f', '%{file}', q], text=True)
        paths = [path or find('JetBrainsMono Nerd Font Mono:style=Regular'),
                 find('JetBrainsMono Nerd Font Mono:style=Bold')]
        extra = [find('Noto Sans Mono'), find('Noto Sans Symbols2'), find('Noto Sans Symbols'), find('DejaVu Sans Mono'),
                 find('Adwaita Mono')]
        self.fonts = [(ImageFont.truetype(p, SIZE), set(TTFont(p, fontNumber=0).getBestCmap())) for p in paths + extra]
        self.base = self.fonts[0][0].getmetrics()[0]
        self.missing, self.cells = set(), {}

    def cell(self, ch, fg, bg, bold, under, strike, width):
        key = (ch, fg, bg, bold, under, strike, width)
        if key in self.cells:
            return self.cells[key]
        w = CW * width
        im = Image.new('RGB', (w, CH), bg)
        d = ImageDraw.Draw(im)
        o = ord(ch)
        if 0x2580 <= o <= 0x259f:
            self.block(d, o, fg, bg)
        elif 0x2800 <= o <= 0x28ff:
            for bit, (x, y) in enumerate([(0, 0), (0, 1), (0, 2), (1, 0), (1, 1), (1, 2), (0, 3), (1, 3)]):
                if o - 0x2800 >> bit & 1:
                    d.ellipse((2 + x * 5, 4 + y * 5, 4 + x * 5, 6 + y * 5), fill=fg)
        elif ch != ' ':
            order = [self.fonts[1 if bold else 0], *self.fonts[2:]]
            font = next((f for f, cmap in order if o in cmap), None)
            if font is None:
                self.missing.add(ch)
                font = order[0][0]
            d.text((0, self.base), ch, font=font, fill=fg, anchor='ls')
        if under:
            d.line((0, CH - 3, w, CH - 3), fill=fg)
        if strike:
            d.line((0, CH // 2, w, CH // 2), fill=fg)
        self.cells[key] = im
        return im

    @staticmethod
    def block(d, o, fg, bg):
        box = lambda x0, y0, x1, y1: d.rectangle((round(x0 * CW), round(y0 * CH), round(x1 * CW) - 1, round(y1 * CH) - 1), fill=fg)
        if o == 0x2580:
            box(0, 0, 1, .5)
        elif o <= 0x2588:
            box(0, 1 - (o - 0x2580) / 8, 1, 1)
        elif o <= 0x258f:
            box(0, 0, (0x2590 - o) / 8, 1)
        elif o == 0x2590:
            box(.5, 0, 1, 1)
        elif o <= 0x2593:
            a = (o - 0x2590) / 4
            d.rectangle((0, 0, CW, CH), fill=tuple(round(f * a + b * (1 - a)) for f, b in zip(fg, bg)))
        elif o == 0x2594:
            box(0, 0, 1, 1 / 8)
        elif o == 0x2595:
            box(7 / 8, 0, 1, 1)
        else:
            quads = [4, 8, 1, 13, 9, 7, 11, 2, 6, 14][o - 0x2596]  # bits: UL, UR, LL, LR
            for bit, (x, y) in enumerate([(0, 0), (.5, 0), (0, .5), (.5, .5)]):
                if quads >> bit & 1:
                    box(x, y, x + .5, y + .5)

    def frame(self, snap):
        (cx, cy, visible), body = snap
        im = Image.new('RGB', (COLS * CW + 2 * PAD, ROWS * CH + 2 * PAD), BG)
        st = {}
        for y, line in enumerate(body.split('\n')[:ROWS]):
            x = 0
            for m in TOKEN.finditer(line):
                if m[1] is not None:
                    sgr(m[1], st)
                ch = m[2]
                if ch is None or x >= COLS or unicodedata.combining(ch) or ch in '\ufe0e\ufe0f\u200d':
                    continue
                fg, bg = st.get('fg', FG), st.get('bg', BG)
                if st.get(7):
                    fg, bg = bg, fg
                if st.get(2):
                    fg = tuple((3 * f + 2 * b) // 5 for f, b in zip(fg, bg))
                if visible and (x, y) == (cx, cy):
                    fg, bg = bg, FG
                width = 2 if unicodedata.east_asian_width(ch) in 'WF' else 1
                im.paste(self.cell(ch, fg, bg, bool(st.get(1)), bool(st.get(4)), bool(st.get(9)), width),
                         (PAD + x * CW, PAD + y * CH))
                x += width
            if visible and y == cy and cx >= x:
                im.paste(FG, (PAD + cx * CW, PAD + y * CH, PAD + (cx + 1) * CW, PAD + (y + 1) * CH))
        return im


def encode(frames, path, renderer, tail=3.0, still=1.6):
    """Real frames in real order; `speed` and trimmed still stretches only change pacing."""
    clock, timeline, run = 0.0, [], 0.0
    for i, (t, speed, snap) in enumerate(frames):
        if not timeline or timeline[-1][1] != snap:
            timeline.append((clock, snap))
            run = 0.0
        gap = (frames[i + 1][0] - t) / speed if i + 1 < len(frames) else 0
        gap = min(gap, max(0, still - run))
        run += gap
        clock += gap
    size = (COLS * CW + 2 * PAD, ROWS * CH + 2 * PAD)
    args = ['ffmpeg', '-loglevel', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-s', '%dx%d' % size,
            '-r', str(FPS), '-i', '-', '-filter_complex',
            'split[a][b];[a]palettegen=max_colors=128:stats_mode=full[p];[b][p]paletteuse=dither=none:diff_mode=rectangle',
            str(path)]
    with subprocess.Popen(args, stdin=subprocess.PIPE) as process:
        at, shown, data = 0, -1, b''
        for n in range(round((clock + tail) * FPS)):
            while at + 1 < len(timeline) and timeline[at + 1][0] <= n / FPS:
                at += 1
            if at != shown:
                shown, data = at, renderer.frame(timeline[at][1]).tobytes()
            process.stdin.write(data)
    if process.returncode:
        raise subprocess.CalledProcessError(process.returncode, args)
    print(f'{path}: {path.stat().st_size / 1e6:.1f} MB, {clock + tail:.0f} s, '
          f'{frames[-1][0] - frames[0][0]:.0f} s of real session')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('cinnamon', type=Path)
    parser.add_argument('--out', type=Path, default=Path(__file__).parent)
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(prefix='cinnamon-demo-'))
    takes = {}
    s = None

    def turn(prompt):
        s.speed = 1.0
        s.type(prompt)
        s.hold(.5)
        s.speed = 2.0
        s.key('Enter')
        s.settle()

    def done(name):
        takes[name] = s.take()
        print(f'===== {name}\n{s.text()}', flush=True)

    try:
        s = Session(args.cinnamon.resolve(), root)
        s.settle(1.5)
        s.take()
        s.hold(1)
        turn('the tests are failing. find out why and fix the code, in a sentence or two')
        done('fix')

        s.speed = 1.0
        s.hold(.6)
        s.key('C-g', 1)
        s.type('undo', .15)
        s.hold(1)
        s.key('Enter', .8)
        s.key('Enter', 1)
        s.settle(1.5)
        done('undo')
        s.key('Escape', 1)
        s.type('/new')
        s.key('Enter', 1)
        s.settle(1.5)
        s.take()

        s.hold(.6)
        turn('time both functions in dedupe.py on 5,000 unique ids and chart the results, lower is '
             'better, with one line of comment')
        done('chart')
        s.type('/new')
        s.key('Enter', 1)
        s.settle(1.5)
        s.take()

        s.hold(.6)
        turn('draw how checkout() decides what to return, as a diagram')
        done('diagram')
    finally:
        if s:
            print('----- last screen\n' + s.text() if len(takes) < 4 else '', flush=True)
            s.close()
        shutil.rmtree(root, ignore_errors=True)
    renderer = Renderer()
    for name, frames in takes.items():
        encode(frames, args.out / f'{name}.gif', renderer)
    if renderer.missing:
        print('no glyph for:', ' '.join(sorted(renderer.missing)))


if __name__ == '__main__':
    main()
