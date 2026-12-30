#!/usr/bin/env python3
"""Check native pipeline parity, then time whole scripts including startup."""
import argparse
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('binary', type=Path, nargs='?', default=Path('zig-out/bin/cinnamon'))
parser.add_argument('--rounds', type=int, default=9)
parser.add_argument('--check', action='store_true', help='parity only')
parser.add_argument("--compare-shells", action="store_true", help="compare portable workloads across installed shells")
parser.add_argument("--shell-dir", type=Path, action="append", default=[], help="extra shell binary directory (repeatable)")
parser.add_argument("--baseline", type=Path, help="previous cinnamon build for --compare-shells")
parser.add_argument("--csv", type=Path, help="save comparison medians and median absolute deviations")
args = parser.parse_args()
if not args.compare_shells and (args.shell_dir or args.csv or args.baseline):
    parser.error("--shell-dir, --csv and --baseline require --compare-shells")
if args.rounds < 1:
    parser.error('--rounds must be positive')
exe = str(args.binary.resolve())
tool = [exe, '--cinnamon-tool']
env = dict(os.environ, LC_ALL='C.UTF-8', PATH='/usr/bin:/bin')
for key in ('BASH_ENV', 'POSIXLY_CORRECT', 'QUOTING_STYLE', 'LOCPATH', '_POSIX2_VERSION', 'CINNAMON_FAST_SHELL'):
    env.pop(key, None)

cases = {
    'dense': 'grep -n const src/routes.zig | head -20',
    'sparse': 'grep -n public src/routes.zig | head -20',
    'count': 'grep const src/routes.zig | wc -l',
    'sed': "sed -n '1,30p' src/routes.zig",
    'list': 'ls -A src | head -10',
    'frequency': 'sort modules.txt | uniq -c | head -10',
    'tail': 'cat src/routes.zig | tail -10',
    'single': 'grep -n public src/routes.zig',
    'chain': 'cut -d _ -f2 modules.txt | sort | uniq -c | head -3',
    'context': 'grep -n -C1 public src/routes.zig | head -4',
    'byte head': 'grep -n const src/routes.zig | head -c 50',
    'fail fast': 'grep absent src/routes.zig | wc -l\ncat modules.txt',
    'miss': 'grep -n absent src/routes.zig',
    'miss head': 'grep -n absent src/routes.zig | head -20',
    'miss count': 'grep absent src/routes.zig | wc -l',
}
cases['mixed'] = '\n'.join(cases[k] for k in ('list', 'sed', 'dense', 'count', 'frequency', 'tail'))
declines = [
    'printf "%s\\n" "$PWD"', "grep -n const src/routes.zig | awk 'NR == 1'",
    'ls /dev/fd | wc -l', 'ls -la src', 'cat modules.txt | head -n 2 modules.txt',
    'head -2 modules.txt\ncat missing.txt', 'grep -n x dense.txt | wc -l',
]


# Use bare Bash + GNU tools, retaining only the execute error contract. A
# consumer closing a pipeline early (141) isn't a failed inspection.
stock_setup = """set -Euo pipefail
trap 'rc=$?; (( rc == 141 )) || exit "$rc"' ERR
trap 'rc=$?; if (( rc == 141 )); then exit 0; fi' EXIT
shopt -s lastpipe
"""


def rendered(script, binary=exe):
    return subprocess.check_output([binary, "--cinnamon-tool", "shell-prelude", binary, script], env=env, text=True) + script


def run(argv):
    p = subprocess.run(argv, cwd=root, env=env, stdin=subprocess.DEVNULL, capture_output=True)
    return p.returncode, p.stdout, p.stderr


def check(label, got, expected):
    for field, a, b in zip(('status', 'stdout', 'stderr'), got, expected):
        if a != b:
            raise SystemExit(f'{label}: {field} {repr(a)[:160]} != expected {repr(b)[:160]}')


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    src = root / 'src'
    src.mkdir()
    (src / '.keep').touch()
    modules = [f'handler_{i % 32}' for i in range(512)]
    for name in sorted(set(modules)):
        (src / f'{name}.zig').write_text('pub fn handle() void {}\n')
    (src / 'routes.zig').write_text(''.join(
        f'const route_{i} = @import("{name}.zig"); // {"public" if i % 47 == 0 else "internal"}\n'
        for i, name in enumerate(modules)))
    (root / 'modules.txt').write_text('\n'.join(modules) + '\n')

    (root / 'dense.txt').write_bytes(b'x\n' * 60000)  # numbering overflows the staging buffer
    if args.compare_shells:
        from shell_comparison import compare
        compare(args, root, env, tool, cases, rendered)
        raise SystemExit()
    jobs = {}
    for name, script in cases.items():
        full = rendered(script)
        # Include the same fallback payload as execute but trap any unexpected
        # decline instead of accidentally measuring the Bash path twice.
        arms = [['bash', '-c', stock_setup + script], ['bash', '-c', full],
                tool + ['shell-native', script, 'exit 125\n' + full]]
        stock, previous, native = map(run, arms)
        if native[0] == 125:
            raise SystemExit(f'{name}: unexpected native decline')
        check(name + ' previous', previous, stock)
        check(name + ' native', native, stock)
        jobs[name] = arms, stock

    for script in declines:
        argv = tool + ['shell-native', script]
        check(script, run(argv), (125, b'', b''))
        full = rendered(script) + '\necho fallback >&2\nexit 17'
        check(script + ' fallback', run(argv + [full]), run(['bash', '-c', full]))
    (root / 'cat').write_text('#!/bin/sh\necho overridden\n')
    (root / 'cat').chmod(0o755)
    for key, value in [('CINNAMON_FAST_SHELL', '0'), ('BASH_ENV', '/dev/null'),
                       ('BASH_FUNC_cat%%', '() { echo wrapper; }'), ('PATH', str(root) + ':' + env['PATH'])]:
        p = subprocess.run(tool + ['shell-native', 'cat modules.txt'], cwd=root,
                           env={**env, key: value}, capture_output=True)
        check(key, (p.returncode, p.stdout, p.stderr), (125, b'', b''))
    print(f'{len(jobs)} parity and {len(declines)} decline/fallback checks plus 4 override checks passed')
    if args.check:
        raise SystemExit()

    print(f'median us/script including startup, {args.rounds} rounds')
    print('command          stock  previous    native  stock/x   prev/x')
    for name, (arms, expected) in jobs.items():
        samples = [[], [], []]
        for r in range(args.rounds):
            for i in range(3):
                arm = (r + i) % 3
                start = time.perf_counter_ns()
                result = run(arms[arm])
                elapsed = time.perf_counter_ns() - start
                check(f'{name} arm {arm}', result, expected)
                samples[arm].append(elapsed / 1000)
        a, b, c = map(statistics.median, samples)
        print(f'{name:<12} {a:9.1f} {b:9.1f} {c:9.1f} {a/c:7.2f}x {b/c:7.2f}x')
