"""Portable success-path comparison for native_pipeline.py --compare-shells."""
import csv
import os
import shutil
import statistics
import subprocess
import time


def compare(args, root, env, tool, cases, rendered):
    # A failed upstream command need not set $? in a POSIX shell. Keep
    # pipefail/ERR tests in native_pipeline.py; don't time unlike results.
    workloads = {k: cases[k] for k in ('single', 'dense', 'count', 'sed', 'list', 'chain')}
    workloads['mixed'] = cases['mixed']
    # Streaming line counts, plus two controls outside the native path.
    workloads['skip'] = 'tail -n +2 large.txt | wc -l'
    workloads['lines'] = 'wc -l large.txt'
    workloads['builtin'] = 'cd src && pwd'
    workloads['fallback'] = 'cat large.txt | tail -n 10'
    (root / 'large.txt').write_bytes(b'record\n' * 32000)
    env = dict(PATH=env['PATH'], LC_ALL=env['LC_ALL'], HOME=str(root))
    search = os.pathsep.join([*(str(p.resolve()) for p in args.shell_dir), env['PATH']])
    shells = {'bash': (['/usr/bin/bash'], env)}
    for name in ('dash', 'mksh', 'ksh93', 'yash', 'zsh', 'brush', 'gosh'):
        path = shutil.which(name, path=search)
        if path:
            shells[name] = ([path, '-f'] if name == 'zsh' else [path], env)
    busybox = shutil.which('busybox', path=search)
    if busybox:
        applets = subprocess.check_output([busybox, '--list'], text=True, env=env).splitlines()
        for shell in ('ash', 'hush'):
            if shell in applets:
                shells[shell] = ([busybox, shell], env)
        # Separate shell-only and integrated BusyBox results. No global links.
        names = 'grep head wc sed ls cut sort uniq cat tail'.split()
        if 'ash' in applets and set(names).issubset(applets):
            links = root / 'applets'
            links.mkdir()
            for name in names:
                (links / name).symlink_to(busybox)
            shells['ash+apps'] = ([busybox, 'ash'], dict(env, PATH=str(links)))

    def invoke(argv, environment):
        start = time.perf_counter_ns()
        p = subprocess.run(argv, env=environment, cwd=root, stdin=subprocess.DEVNULL,
                           capture_output=True)
        return (p.returncode, p.stdout, p.stderr), (time.perf_counter_ns() - start) / 1000

    def cinnamon(binary, name, script):
        full = 'exec 3>&2 2>&1\n' + rendered(script, binary)
        if name == 'builtin':
            return ['/usr/bin/bash', '-c', full]
        # Fail if a native workload silently falls back (or vice versa).
        probe = [binary, '--cinnamon-tool', 'shell-native', script]
        result, _ = invoke(probe, env)
        if binary == tool[0] and (result[0] == 125) != (name == 'fallback'):
            raise SystemExit(f'{name}: unexpected dispatch for {binary}: {result[0]}')
        return [*probe, full]

    print('Shell executables:', ', '.join(f'{s}={p[0]}' for s, (p, _) in shells.items()))
    rows = []
    for name, script in workloads.items():
        arms = {k: ([*cmd, '-c', script], e) for k, (cmd, e) in shells.items()}
        if args.baseline:
            arms['before'] = (cinnamon(str(args.baseline.resolve()), name, script), env)
        arms['cinnamon'] = (cinnamon(tool[0], name, script), env)
        expected, _ = invoke(*arms['bash'])
        if expected[0] or expected[2] or not expected[1]:
            raise SystemExit(f'{name}: invalid Bash reference {str(expected)[:120]}')
        for label, arm in arms.items():
            result, _ = invoke(*arm)
            if result != expected:
                raise SystemExit(f'{name}/{label} mismatch: {str(result)[:130]} vs {str(expected)[:130]}')
        if args.check:
            continue
        samples = {k: [] for k in arms}
        order = list(arms)
        for _ in range(args.rounds):
            for label in order:
                result, us = invoke(*arms[label])
                if result != expected:
                    raise SystemExit(f'{name}/{label}: inconsistent output/status')
                samples[label].append(us)
            order = order[1:] + order[:1]
        for label, values in samples.items():
            median = statistics.median(values)
            mad = statistics.median(abs(x - median) for x in values)
            rows.append((name, label, round(median, 1), round(mad, 1)))
    print(f'{len(workloads)} workloads × {len(arms)} arms matched Bash stdout, stderr and status')
    if args.check:
        return
    print(f'Median µs/script over {args.rounds} rounds (fresh process, warm files)')
    print('arm'.ljust(10), *(f'{name:>9}' for name in workloads))
    for label in arms:
        print(label.ljust(10), *(f'{us:9.1f}' for _, key, us, _ in rows if key == label))
    if args.csv:
        with args.csv.open('w', newline='') as f:
            writer = csv.writer(f)
            writer.writerow(('workload', 'arm', 'median_us', 'mad_us'))
            writer.writerows(rows)
