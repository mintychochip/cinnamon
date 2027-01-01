#!/usr/bin/env python3
"""Check real Bash output/status, then alternate stock and fast cinnamon preludes."""
import argparse
import os
from pathlib import Path
import shlex
import statistics
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('binary', type=Path, nargs='?', default=Path('zig-out/bin/cinnamon'))
parser.add_argument('--baseline', type=Path, help='also verify and time an earlier cinnamon binary instead of timing stock')
parser.add_argument('--rounds', type=int, default=7)
parser.add_argument('--repeat', type=int, default=40, help='calls per shell; 1 includes startup per operation')
parser.add_argument('--check', action='store_true', help='parity only')
args = parser.parse_args()
exe = str(args.binary.resolve())
env = dict(os.environ, LC_ALL='C.UTF-8', PATH='/usr/bin:/bin')
for key in ('BASH_ENV', 'POSIXLY_CORRECT', 'QUOTING_STYLE', 'LOCPATH', '_POSIX2_VERSION', 'CINNAMON_FAST_SHELL'):
    env.pop(key, None)

cases = {
    'cd': 'cd sub && cd ..', 'ls': 'ls -A sub', 'grep': 'grep -n needle data',
    'cat': 'cat data', 'head': 'head -12 data', 'tail': 'tail -12 data',
    'wc': 'wc -l data', 'sed': 'sed -n 12,24p data', 'sort': 'sort -u data',
    'uniq': 'uniq -c data', 'cut': 'cut -d: -f2 data',
    'basename': 'basename sub/file.txt .txt', 'dirname': 'dirname sub/file.txt',
    'fallback': 'ls -l sub',
    'big head': 'head -n 12 log', 'big tail': 'tail -n 12 log',
    'big bytes': 'tail -c 80 log', 'pipeline': 'grep -n needle data | head -1',
    'quoted': "sed -n '12,24p' data", 'regex': "grep 'n.edle' data",
    'big sed': "sed -n '120,140p' log",
}
extra = [
    'cd sub && pwd && cd -', 'cd sub && ls', 'ls -a', 'ls -- missing',
    'cat binary empty data', 'cat -n data', 'cat large', 'cat missing',
    'head -c 1 binary', 'tail -n +2 data', 'wc data', 'wc -lw binary',
    'sed -n "1p;2,4p" data', 'sed -n /needle/p data', 'sort -ru binary',
    'uniq -d binary', 'cut -f1 binary', 'grep missing data', 'grep -i N data',
    'grep -C1 needle data', 'grep -c needle data', 'grep -vq needle data',
    'basename -- -dash', "dirname '///a///b///'", "basename 'x/*' '*'",
    'printf "hi\\n" | cat | head -1 | tail -1 | wc -l',
    'hash -p /usr/bin/false cat; cat data', 'PATH=$PWD/bin:$PATH cat data',
    "sed -n '1p;$p' log", "sed -n '49998,$p' log", "sed -n '1200p;3p' log",
    'head -c 0 log', 'tail -0 log', 'head -1 large', 'tail -1 large',
    'head -n 1000 log', 'tail -n 1000 log', 'tail -n +40000 log',
    'grep -Fn a.b data', 'grep -n missing data', 'grep -n needle data | wc -l',
    'command -v cat', 'cat data | head -1', 'ls -1 sub | sort',
    'cut -c1-4 data', 'cut -c 3,5-7,9- data', 'cut -b -4 binary', 'cut -c2 binary',
    "grep -E 'needle|^7:' data", "grep -cE 'a+b?c*' data", "grep -E 'x{2}' data",
    'grep -r needle sub', 'grep -rn . sub', 'grep -rl needle .', 'grep -r needle sub//',
    'find sub', 'find sub -type f', "find sub -name 'f 1*'", "find . -maxdepth 1 -path '*da*'",
    'find missing', 'find bin -type l',
]


def prelude(script, fast, worker=None, binary=exe):
    return subprocess.check_output([binary, '--cinnamon-tool', 'shell-prelude', worker or binary, script],
                                   env=dict(env, CINNAMON_FAST_SHELL=str(int(fast))), text=True)


def run(script, capture=True):
    p = subprocess.run(['bash', '-c', script], env=env, cwd=root, stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE if capture else subprocess.DEVNULL, stderr=subprocess.PIPE)
    return p.returncode, p.stdout, p.stderr


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root/'sub').mkdir()
    for i in range(64):
        (root/'sub'/f'f {i}').touch()
    (root/'sub'/'.hidden').touch()
    (root/'data').write_text(''.join(f'{i % 71}:sample line\n' for i in range(1024)) + 'hit:needle')
    (root/'empty').touch()
    (root/'binary').write_bytes(b'x\x00a\n\xff\n\nend')
    (root/'log').write_bytes(b'0123456789: log entry\n' * 50000 + b'last')
    (root/'large').write_bytes(b'x' * 140000)
    (root/'bin').mkdir()
    (root/'bin'/'cat').write_text('#!/bin/sh\necho override\n')
    (root/'bin'/'cat').chmod(0o755)
    pairs = {}
    for script in [*cases.values(), *extra]:
        pair = [prelude(script, fast) + script for fast in (False, True)]
        stock, fast = map(run, pair)
        if stock != fast:
            raise SystemExit(f'{script}: mismatch: {str(stock)[:160]} != {str(fast)[:160]}')
        if args.baseline:
            pair[0] = prelude(script, True, binary=str(args.baseline.resolve())) + script
            if run(pair[0]) != stock:
                raise SystemExit(f'{script}: previous binary disagrees with stock')
        pairs[script] = pair
    # A wrapper silently delegating every call would also pass parity.
    for name, script in cases.items():
        if name in ('cd', 'fallback', 'basename', 'dirname', 'pipeline', 'regex'):
            continue
        # A failing stand-in must be observed even on the very first call.
        probe = prelude(script, True, '/bin/false') + script
        if run(probe)[0] != 1:
            raise SystemExit(f"{name}: wrapper not reached")
        command, *argv = shlex.split(script)
        worker = shlex.join([exe, '--cinnamon-tool', 'shell-' + command, *argv])
        if run(worker) != run(script):
            raise SystemExit(f'{name}: native path did not match')
    for name in ('basename', 'dirname'):
        script = cases[name]
        if run(prelude(script, True) + 'declare -F ' + name)[0]:
            raise SystemExit(f'{name}: missing shell function')
    print(f'{len(pairs)} parity checks passed')
    if args.check:
        raise SystemExit()
    print(f'median us/call, {args.rounds} rounds x {args.repeat} calls including shell startup')
    label = 'before' if args.baseline else 'stock'
    print(f'command    {label:>7}     fast    speedup')
    for name, script in cases.items():
        samples = [[], []]
        scripts = [s[:-len(script)] + f'for ((i=0;i<{args.repeat};i++)); do {script}; done' for s in pairs[script]]
        for r in range(args.rounds):
            for arm in (r % 2, 1 - r % 2):
                start = time.perf_counter_ns()
                status, _, err = run(scripts[arm], capture=False)
                elapsed = time.perf_counter_ns() - start
                if status or err:
                    raise SystemExit(f'{script}: {status}, {err!r}')
                samples[arm].append(elapsed / 1000 / args.repeat)
        a, b = map(statistics.median, samples)
        print(f'{name:<10} {a:7.1f} {b:8.1f} {a/b:8.2f}x')
