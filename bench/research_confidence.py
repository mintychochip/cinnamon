"""Offline paired A/B: python3 bench/research_confidence.py [zig-out/bin/sairen]

Compare point Pareto on observed means to the native confidence archive on
exactly the same blocks. Independent symmetric integer jitter plus a common
block offset preserves the known population means. Report both erroneous
frontier losses and extra survivors: retaining everything isn't a win.
"""
import argparse
import json
import random
import statistics
import subprocess


# Minimize latency, maximize throughput. Close tradeoffs plus a borderline
# dominated alternative, an obvious loser, and a hard-limit violation.
TRUTH = {'baseline': (100, 100), 'fast': (99, 99), 'wide': (101, 101),
         'near': (102, 98), 'slow': (124, 76), 'invalid': (200, 200)}
LIMIT = 150


def pareto(rows):
    feasible = {name: row for name, row in rows.items() if row[0] <= LIMIT}
    return {name for name, (t, q) in feasible.items()
            if not any(x <= t and y >= q and (x < t or y > q)
                       for x, y in feasible.values())}


def fixture(seed):
    rng = random.Random(seed)
    samples = {name: [] for name in TRUTH}
    for _ in range(16):
        dt, dq = rng.randint(-10, 10), rng.randint(-10, 10)
        for name, (t, q) in TRUTH.items():
            samples[name].append((t + dt + rng.randint(-5, 5),
                                  q + dq + rng.randint(-5, 5)))
    means = {name: tuple(map(statistics.mean, zip(*pairs)))
             for name, pairs in samples.items()}
    lines = [f'metric latency lower ms max={LIMIT}', 'metric throughput higher ops']
    lines.extend(f'{name} {t} {q}' for name, (t, q) in means.items())
    for name, pairs in samples.items():
        lines.extend(f'#sample {name} {t} {q}' for t, q in pairs)
    return '\n'.join(lines) + '\n', pareto(means)


def main(binary):
    truth = pareto(TRUTH)
    trials = 32
    missed = [0, 0]
    extra = [0, 0]
    for seed in range(trials):
        log, point = fixture(seed)
        result = subprocess.run([binary, '--sairen-tool', 'tradeoff', '--search'],
                                input=log, text=True, capture_output=True, timeout=10)
        assert result.returncode == 0, result
        names = json.loads(result.stdout)['archive']
        confidence = set(names)
        assert len(names) == len(confidence) and point <= confidence <= TRUTH.keys(), seed
        assert not confidence.intersection({'invalid', 'slow'}), (seed, confidence)
        for i, keep in enumerate((point, confidence)):
            missed[i] += len(truth - keep)
            extra[i] += len(keep - truth)
    print(f'{trials} paired logs, 16 repeats each; A point / B confidence')
    print('true frontier members lost A/B:', *missed, 'of', trials * len(truth))
    print('dominated members retained A/B:', *extra, 'of', trials * 2)
    assert missed[1] < missed[0], missed


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', nargs='?', default='zig-out/bin/sairen')
    main(parser.parse_args().binary)
