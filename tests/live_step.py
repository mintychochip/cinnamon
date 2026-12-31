#!/usr/bin/env python3
"""Check one in-place preview in real PTYs, with and without Kitty graphics."""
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
from http.server import HTTPServer

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'bench'))
from goal_evidence import Chat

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


def run(binary, graphics):
    with tempfile.TemporaryDirectory() as folder, HTTPServer(('127.0.0.1', 0), Chat) as server:
        root = Path(folder)
        env = dict(PATH=os.environ['PATH'], HOME=folder, CINNAMON_CONFIG_DIR=folder,
                   XDG_STATE_HOME=folder, XDG_RUNTIME_DIR=folder,
                   TERM='xterm-kitty' if graphics else 'xterm-256color',
                   CINNAMON_MOUSE='0', CINNAMON_CHRISTMAS='0', LAYA_API_BASE='http://127.0.0.1:9')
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
