"""Offline search ablation: python3 bench/research_search.py SAIREN

Score all evaluated points, not just the recommendation. Minimize the sum of
both costs; coverage counts distinct Pareto objective pairs, not tied IDs.
Noise is frozen per coordinate so every policy faces the same rough surface.
"""
import argparse
from itertools import product
import json
from random import Random
from statistics import mean
import subprocess


POLICIES = ('grid', 'population', 'surrogate')
BUDGET = 14  # Includes baseline. Two orderings x five landscapes x three policies.
PATIENCE = 5


def landscapes():
    rng = Random(42)
    noise = {(x, y): (rng.randint(-8, 8), rng.randint(-8, 8))
             for x, y in product(range(6), repeat=2)}

    def joint(x, y):
        # Every single-coordinate change is worse than the baseline.
        if not x or not y:
            return 50 + x + y, 50 + x + y
        return 15 + (x - 4)**2 + (y - 3)**2, 18 + (x - 3)**2 + (y - 3)**2

    def disconnected(x, y):
        # Two islands; every point between them is dominated.
        wall = 50 if x in (2, 3) else 0
        return 10 + x*x + (y - 2)**2 + wall, 10 + (5 - x)**2 + (y - 2)**2 + wall

    def noisy(x, y):
        a, b = noise[x, y]
        return 20 + (x - 4)**2 + (y - 3)**2 + a, 20 + (x - 2)**2 + (y - 3)**2 + b

    def irrelevant(x, y, z, w):
        return 20 + (x - 2)**2 + (z - 1)**2, 20 + (x - 1)**2 + (z - 1)**2

    def correlated(x, y):
        cost = 20 + (x - 3)**2 + (y - 4)**2
        return cost, 2 * cost + x - y

    for fn in (joint, disconnected, noisy, irrelevant, correlated):
        shape = (3, 2, 3, 2) if fn is irrelevant else (6, 6)
        points = list(product(*(range(n) for n in shape)))
        # Reverse nonzero levels too, preserving both the baseline and oracle.
        for order in ('forward', 'reverse'):
            values = [fn(*p) if order == 'forward' else
                      fn(*((-i) % n for i, n in zip(p, shape))) for p in points]
            yield f'{fn.__name__}/{order}', shape, points, values


def frontier(values):
    best = set()
    lowest = float('inf')
    for x, y in sorted(values):
        if y < lowest:
            best.add((x, y))
            lowest = y
    return best


def greedy(points, values):
    """First strict improvement, changing one categorical axis at a time."""
    history = [0]
    incumbent = 0
    while len(history) < BUDGET:
        for i, p in enumerate(points):
            if i not in history and sum(a != b for a, b in zip(p, points[incumbent])) == 1:
                history.append(i)
                if sum(values[i]) < sum(values[incumbent]):
                    incumbent = i
                break
        else:
            break  # No unmeasured one-step move left.
    return history


def query(binary, lines):
    res = subprocess.run([binary, '--sairen-tool', 'tradeoff', '--search'],
                         input='\n'.join(lines) + '\n', text=True, capture_output=True, timeout=10)
    if res.returncode:
        raise RuntimeError((lines, res.stderr, res.stdout))
    return json.loads(res.stdout)


def native(binary, policy, shape, values, budget=BUDGET):
    lines = ['metric latency lower', 'metric memory lower', 'baseline %d %d' % values[0]]
    for k, size in enumerate(shape):
        lines.append(f'#axis a{k} ' + ' '.join(map(str, range(size))))
    lines += [f'#policy {policy}', f'#budget {budget}', '#point baseline 0']
    measured = {'baseline': 0}
    while True:
        reply = query(binary, lines)
        archive = reply['archive']
        if not isinstance(archive, list) or not archive or not set(archive) <= measured.keys():
            raise ValueError(('invalid archive', lines, reply))
        i = reply['next_id']
        if len(measured) == min(budget, len(values)):
            expected = 'EXHAUSTED' if budget > len(values) else 'BUDGET'
            if i is not None or reply['status'] != expected:
                raise ValueError(('expected ' + expected, lines, reply))
            # Replay the predicted stopping prefix with native patience enabled.
            ids = list(measured.values())
            stop = len(converged([values[j] for j in ids]))
            prefix = lines[:len(lines) - 2 * (len(ids) - stop)] + [f'#patience {PATIENCE}']
            replay = query(binary, prefix)
            if stop < len(ids):
                expected = 'PLATEAU'
            if replay['next_id'] is not None or replay['status'] != expected:
                raise ValueError(('expected ' + expected, prefix, replay))
            before = query(binary, prefix[:-3] + prefix[-1:])
            if before['next_id'] != ids[stop - 1]:
                raise ValueError(('unexpected choice before stop', prefix, before))
            return ids
        if type(i) is not int or not 0 <= i < len(values) or i in measured.values():
            raise ValueError(('invalid or repeated choice', lines, reply))
        name = f'exp{len(measured)}'
        measured[name] = i
        lines += [f'#point {name} {i}', f'{name} %d %d' % values[i]]


def converged(trace):
    # Counterfactual stop on the identical trace, without consulting the oracle.
    last_change = 0
    previous = set()
    for n in range(1, len(trace) + 1):
        current = frontier(trace[:n])
        if current != previous:
            previous, last_change = current, n
        if n - last_change >= PATIENCE:
            return trace[:n]
    return trace


def score(trace, oracle):
    regret = min(map(sum, trace)) - min(map(sum, oracle))
    return int(regret == 0), len(oracle.intersection(trace)) / len(oracle), regret, len(trace)


def main(binary):
    # Exercise exhaustion separately from the equal-budget comparison.
    for policy in POLICIES:
        native(binary, policy, (2, 2), [(5, 5), (6, 6), (7, 7), (3, 3)], budget=5)
    print(f'budget={BUDGET} baseline included; stale stop after {PATIENCE} unchanged fronts')
    print('case policy stop hit coverage regret evaluations')
    results = {}
    for case, shape, points, values in landscapes():
        oracle = frontier(values)
        for policy in ('greedy', *POLICIES):
            ids = greedy(points, values) if policy == 'greedy' else native(binary, policy, shape, values)
            full = [values[i] for i in ids]
            for stop, trace in [('fixed', full), ('stale', converged(full))]:
                row = score(trace, oracle)
                results.setdefault((policy, stop), []).append(row)
                print(case, policy, stop, '%d %.3f %d %d' % row)
    for (policy, stop), rows in results.items():
        print('mean', policy, stop, '%.3f %.3f %.2f %.2f' % tuple(map(mean, zip(*rows))))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary')
    main(parser.parse_args().binary)
