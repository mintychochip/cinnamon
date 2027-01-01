"""Offline replay: python3 bench/research_history.py BEFORE AFTER [--pairs 20]."""
import argparse
import json
from pathlib import Path
from statistics import median
import subprocess
import tempfile
import time


LOG = '''metric latency lower ms
metric memory lower MB
baseline 100±1 10
#trial fast baseline vectorize
fast 70 12 ref=side
#result fast frontier side
#trial lean baseline compact
lean 90 8
#result lean kept
#trial broken lean shrink buffer
#result broken failed bounds check
#trial mix fast,lean combine layouts
mix 110 14
#result mix dropped
#trial retry lean reduce copying
retry 80 9
#trial next fast,lean combine with smaller chunks
'''
BAD = [
    '#trial bad missing typo', '#trial bad bad self', '#trial bad lean,lean duplicate',
    '#trial bad broken failed parent', '#trial bad next pending parent',
    '#trial fast baseline reused', '#result missing kept', '#result fast dropped',
    '#result next kept', '#result retry failed late', 'broken 1 2',
]


def call(binary, path, *flags):
    start = time.perf_counter_ns()
    p = subprocess.run([binary, '--sairen-tool', 'tradeoff', *flags, path],
                       capture_output=True, timeout=10)
    elapsed = (time.perf_counter_ns() - start) / 1e6
    assert p.returncode >= 0, p
    return p, elapsed


def replay(a, b, path, pairs):
    lines = LOG.splitlines(keepends=True)
    for stop in range(3, len(lines) + 1):
        path.write_text(''.join(lines[:stop]))
        old, new = [call(binary, path, '--charts')[0] for binary in (a, b)]
        assert old.returncode == new.returncode == 0 and old.stdout == new.stdout, stop
        res, _ = call(b, path, '--history')
        assert res.returncode == 0, res
        graph = json.loads(res.stdout)
        last = lines[stop - 1].split()
        if last[0] == '#trial':
            assert graph[-1]['name'] == last[1] and graph[-1]['parents'] == last[2].split(',')
            assert graph[-1]['idea'] == ' '.join(last[3:]) and graph[-1]['status'] == 'pending'
        elif last[0] == '#result':
            assert graph[-1]['status'] == last[2] and graph[-1]['detail'] == ' '.join(last[3:])
        else:
            assert graph[-1]['row'] == lines[stop - 1].strip() and graph[-1]['status'] == 'measured'
    assert [t['status'] for t in graph] == ['measured', 'frontier', 'kept', 'failed', 'dropped', 'measured', 'pending']
    print('matching charts and replay checkpoints:', len(lines) - 2)
    rejected = [0, 0]
    for bad in BAD:
        path.write_text(LOG + bad + '\n')
        for i, binary in enumerate((a, b)):
            res, _ = call(binary, path, '--charts')
            rejected[i] += res.returncode != 0
    assert rejected[1] == len(BAD), rejected
    print('invalid histories rejected A/B:', rejected, 'of', len(BAD))
    path.write_text(LOG)
    samples = [[], []]
    for k in range(pairs):
        for i in (k % 2, 1 - k % 2):
            res, elapsed = call((a, b)[i], path, '--charts')
            assert res.returncode == 0 and res.stdout == old.stdout
            samples[i].append(elapsed)
    delta = [y - x for x, y in zip(*samples)]
    print('charts ms A/B medians:', *map(median, samples), 'paired B-A:', median(delta),
          'B faster:', sum(d < 0 for d in delta), 'of', pairs)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('before')
    parser.add_argument('after')
    parser.add_argument('--pairs', type=int, default=20)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        replay(args.before, args.after, Path(tmp) / 'autoresearch.metrics', args.pairs)
