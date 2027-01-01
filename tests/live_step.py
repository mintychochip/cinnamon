#!/usr/bin/env python3
"""Check one in-place preview in real PTYs, with and without Kitty graphics."""
import json
import os
from pathlib import Path
import pexpect
import re
import shlex
import struct
import subprocess
import sys
import tempfile
import threading
import time
from http.server import HTTPServer

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'bench'))
from goal_evidence import Chat
from modeling.workflow import moving_arm

UPLOAD = r'\x1b_Ga=t,q=2,f=32,s=640,v=320,o=z,i=(\d+),m=[01];'
PLACEMENT = r'\x1b_Ga=p,U=1,q=2,i=(\d+),p=1,c=(\d+),r=(\d+)\x1b\\'
BLOCK = r'[▀▄█]'


def drain(proc, seconds=.15):
    proc.expect(pexpect.TIMEOUT, timeout=seconds)
    seen = proc.before
    if seen:  # TIMEOUT leaves its input in pexpect's matching buffer
        proc.expect(r"(?s).+")
    return seen


def image(proc, graphics):
    if graphics:
        proc.expect(UPLOAD)
        ident = proc.match[1]
        proc.expect(PLACEMENT)
        assert proc.match[1] == ident
        frame = ident, proc.match[2], proc.match[3]
    else:
        proc.expect(BLOCK)
        frame = None
    assert "Live STEP" not in drain(proc)
    return frame


def quiet(proc, graphics):
    match = proc.expect([UPLOAD if graphics else BLOCK, pexpect.TIMEOUT], timeout=.45)
    assert match == 1, 'pin redrew unexpectedly'
    seen = proc.before
    if seen:
        proc.expect(r"(?s).+")
    assert not re.search(r"Live STEP|\(last good\)| · r\d", seen), seen[-300:]
    return seen


def deleted(proc, ident):
    proc.expect_exact(f'\x1b_Ga=d,d=I,q=2,i={ident}\x1b\\')


def bmp(path, rgb):
    pixels = bytes(reversed(rgb)) + b'\0'
    path.write_bytes(struct.pack('<2sIHHI', b'BM', 54 + len(pixels), 0, 0, 54)
                     + struct.pack('<IiiHHIIIIII', 40, 1, 1, 1, 24, 0, len(pixels), 0, 0, 0, 0)
                     + pixels)


def save(revisions, model, path):
    """Replaces the pinned file once, with a model's last draft."""
    made = path.with_name(f'.{model}.step')
    subprocess.run([revisions, model, made, '--delay', '0'], check=True, stdout=subprocess.DEVNULL)
    made.replace(path)


def modeling(proc, root, graphics):
    path = root / 'exports' / 'draft pyramid.obj'
    pyramid = ('v 0 0 0\nv 2 0 0\nv 0 2 0\nv 0 0 1\n'
               'f 1 3 2\nf 1 2 4\nf 2 3 4\nf 3 1 4\n')
    path.write_text(pyramid)
    proc.send('/modeling quad exports/draft pyramid.obj\r')
    quad = image(proc, graphics)
    proc.send('/modeling front\r')
    if graphics:
        deleted(proc, quad[0])
    front = image(proc, graphics)
    if graphics:
        assert front[0] != quad[0] and front[1:] == quad[1:]

    # Invalid controls must not replace the watched path with a filename.
    proc.send('/modeling zoom nan\r')
    proc.expect_exact('Usage: /modeling zoom')
    quiet(proc, graphics)
    previous = front
    for command in ('orbit 25 -15', 'zoom 1.5', 'pan 10 -5', 'wireframe', 'xray', 'material', 'fit', 'solid'):
        proc.send(f'/modeling {command}\r')
        if graphics:
            deleted(proc, previous[0])
        current = image(proc, graphics)
        if graphics:
            assert current[0] != previous[0] and current[1:] == previous[1:]
        previous = current

    # Keep the last good frame during the two-second export grace period.
    started = time.monotonic()
    path.write_text('v 0 0 0\nf 1 2\n')
    assert 'Waiting for' not in quiet(proc, graphics)
    proc.expect_exact('Preview stale', timeout=4)
    assert time.monotonic() - started >= 2
    assert 'Waiting for' not in proc.before
    drain(proc)
    path.write_text(pyramid.replace('v 0 0 1', 'v 0 0 3'))
    if graphics:
        deleted(proc, previous[0])
    recovered = image(proc, graphics)
    if graphics:
        assert recovered[0] != previous[0] and recovered[1:] == front[1:]
    proc.send('\x0c')  # A full repaint must no longer include the warning.
    repaint = drain(proc, .45)
    assert re.search(UPLOAD if graphics else BLOCK, repaint)
    assert 'Preview stale' not in repaint
    proc.send('/unpin\r')
    if graphics:
        deleted(proc, recovered[0])
    drain(proc, .3)
    path.write_text(pyramid)
    quiet(proc, graphics)


    # Fresh pin: every successful main-file revision is archived once.
    arm = root / "moving.bbmodel"
    arm.write_text(json.dumps(moving_arm()))
    proc.send("/modeling moving.bbmodel\r")
    image(proc, graphics)
    for control, label in [("tree", "tip"), ("select arm", "Selected"), ("all", None),
                           ("clips", "wave"), ("play wave", "Playing"), ("time 1.25", "Paused"),
                           ("stop", None), ("section z", "section ·"), ("dimensions", "dimensions ·"),
                           ("normal", None), ("diff moving.bbmodel", "green added")]:
        proc.send(f"/modeling {control}\r")
        if label:
            proc.expect_exact(label)
            drain(proc)
        else:
            image(proc, graphics)
    proc.send("/modeling normal\r")
    image(proc, graphics)
    original = arm.read_bytes()
    changed = moving_arm()
    changed["elements"][1]["to"][1] = 2
    updated = json.dumps(changed).encode()
    arm.write_bytes(updated)
    image(proc, graphics)
    proc.send("/modeling history\r")
    proc.expect_exact("Revisions 1–2")
    drain(proc)
    proc.send("/modeling restore 1 restored arm.bbmodel\r")
    proc.expect_exact("Revision saved")
    assert (root / "restored arm.bbmodel").read_bytes() == original
    proc.send("/modeling restore 2 restored arm.bbmodel\r")
    proc.expect_exact("Destination exists")
    assert (root / "restored arm.bbmodel").read_bytes() == original
    for control, label in [("compare 1", "Revision 1"), ("normal", None), ("gizmo rotate", "rotate ·"),
                           ("rotate 0 0 90", "Z 90.00"), ("reset", None), ("scale 1 1 2", "Z 2.00")]:
        proc.send(f"/modeling {control}\r")
        if label:
            proc.expect_exact(label)
            drain(proc)
        else:
            image(proc, graphics)
    proc.send("/modeling export edited.obj\r")
    proc.expect_exact("Exported posed triangles")
    assert (root / "edited.obj").stat().st_size > 0
    assert arm.read_bytes() == updated
    proc.send("/modeling reset\r")
    image(proc, graphics)
    proc.send("/modeling diff missing.bbmodel\r")
    proc.expect_exact("Preview stale", timeout=5)
    (root / "missing.bbmodel").write_bytes(arm.read_bytes())
    proc.expect_exact("green added", timeout=5)
    drain(proc)
    proc.send("/unpin\r")
    drain(proc)
    quiet(proc, graphics)


def run(binary, graphics):
    with tempfile.TemporaryDirectory() as folder, HTTPServer(('127.0.0.1', 0), Chat) as server:
        root = Path(folder)
        env = dict(PATH=os.environ['PATH'], HOME=folder, CINNAMON_CONFIG_DIR=folder,
                   XDG_STATE_HOME=folder, XDG_RUNTIME_DIR=folder,
                   TERM='xterm-kitty' if graphics else 'xterm-256color',
                   # Finish the mock reply (including its GOAL footer) before testing idle pins.
                   CINNAMON_WPM='0', CINNAMON_MOUSE='0', CINNAMON_CHRISTMAS='0',
                   CINNAMON_DECIDER='off', CINNAMON_CLASSIFY='off')
        args = ['--base-url', f'http://127.0.0.1:{server.server_port}/v1', '--model', 'mock-1']
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                       check=True, stdout=subprocess.DEVNULL)
        (root / 'exports').mkdir()
        path = root / 'exports' / 'draft bracket.step'
        revisions = root / 'revisions'
        subprocess.run(['zig', 'build-exe', ROOT / 'examples' / 'live-step' / 'revisions.zig',
                        f'-femit-bin={revisions}'], cwd=root, check=True)
        server.calls = 0
        server.report = 'The agent finished its edits.'
        server.script = ("cd exports; m.pin 'draft bracket.step'; "
                         "while [[ ! -e ../start-export ]]; do sleep .05; done; "
                         f"{shlex.quote(str(revisions))} bracket 'draft bracket.step' --delay .8; "
                         "m.3d inspect 'draft bracket.step' > ../inspect.json; "
                         "while [[ ! -e ../finish-export ]]; do sleep .05; done")
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with pexpect.spawn(str(binary), args, env=env, cwd=root, dimensions=(32, 90),
                               encoding='utf8', timeout=10) as proc:
                proc.expect_exact('Ask cinnamon')
                proc.send('Pin and revise the bracket.\r')
                proc.expect_exact('Waiting for draft bracket.step…')
                (root / 'start-export').touch()
                previous = image(proc, graphics)
                for _ in range(2):
                    if graphics:
                        deleted(proc, previous[0])
                    current = image(proc, graphics)
                    if graphics:
                        assert current[0] != previous[0] and current[1:] == previous[1:]
                    previous = current
                (root / 'finish-export').touch()
                proc.expect_exact(server.report)
                drain(proc, .45)

                evidence = json.loads((root / "inspect.json").read_text())
                assert evidence["format"] == "step" and evidence["mesh"]["triangles"] > 0

                # A partial export must not flash a waiting label or upload pixels.
                path.write_text(path.read_text().split('END-ISO-10303-21;')[0])
                assert "Waiting for" not in quiet(proc, graphics)
                save(revisions, 'knob', path)
                if graphics:
                    deleted(proc, previous[0])
                current = image(proc, graphics)
                if graphics:
                    assert current[0] != previous[0] and current[1:] == previous[1:]
                proc.setwinsize(25, 76)
                resized = image(proc, graphics)
                if graphics:
                    assert resized[0] == current[0] and resized[1:] != current[1:]
                    proc.send('\x0c')  # clear screen; current raster gets uploaded again
                    assert image(proc, graphics) == resized
                proc.send('/unpin\r')
                if graphics:
                    deleted(proc, resized[0])
                drain(proc, .3)
                save(revisions, 'enclosure', path)
                quiet(proc, graphics)
                assert server.calls == 2, server.calls

                # The exact same widget can watch a regular image instead of STEP.
                bitmap = root / 'view.bmp'
                proc.send('/pin view.bmp\r')
                proc.expect_exact('Waiting for view.bmp…')
                bmp(bitmap, (230, 29, 48))
                first = image(proc, graphics)
                bmp(bitmap, (30, 240, 32))
                if graphics:
                    deleted(proc, first[0])
                second = image(proc, graphics)
                if graphics:
                    assert second[0] != first[0] and second[1:] == first[1:]
                server.calls = 0
                server.script = 'm.pin --clear'
                server.report = 'The agent removed the pin.'
                proc.send('Remove the pin.\r')
                if graphics:
                    deleted(proc, second[0])
                proc.expect_exact(server.report)
                bmp(bitmap, (45, 107, 231))
                quiet(proc, graphics)
                modeling(proc, root, graphics)
                proc.send('/exit\r')
                proc.expect(pexpect.EOF)
                assert server.calls == 2, server.calls
        finally:
            server.shutdown()
    print('ok:', 'native graphics' if graphics else 'half-block fallback', 'live image pin')


if __name__ == '__main__':
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / 'zig-out/bin/cinnamon').resolve()
    run(binary, False)
    run(binary, True)
