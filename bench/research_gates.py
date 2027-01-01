"""Offline A/B replays: python3 bench/research_gates.py [binary] [--case fidelity|criticism]."""
import argparse
import json
import subprocess


def search(binary, lines):
    result = subprocess.run([binary, '--sairen-tool', 'tradeoff', '--search'],
                            input='\n'.join(lines) + '\n', capture_output=True,
                            text=True, timeout=10)
    assert result.returncode == 0, (result.stdout, result.stderr)
    return json.loads(result.stdout)


def fidelity(binary):
    # Fit an integer constant by squared error. Charge actual examples scored,
    # not wall clock. Test both representative and shifted cheap subsets.
    trials = {f't{i}': i for i in range(40)}
    for label, shift in [('representative', 1), ('shifted', 12)]:
        totals = {'full_examples': 0, 'proxy_examples': 0, 'matches': 0,
                  'regret': 0, 'tasks': 0}
        for target in range(8, 28, 2):
            cheap = [target + shift] * 4
            full = cheap + [target - shift] * 4 + [target] * 92

            def score(name, examples, arm):
                totals[arm] += len(examples)
                return sum((trials[name] - y) ** 2 for y in examples)

            initial = ['metric loss lower', 'baseline 999999']
            exhaustive = {k: score(k, full, 'full_examples') for k in trials}
            a = search(binary, initial + [f'{k} {v}' for k, v in exhaustive.items()])
            optimum = min(exhaustive.values())
            assert min(exhaustive[k] for k in a['validated']) == optimum

            log = initial + ['#fidelity lower 0.2']
            log += [f'#proxy {k} {score(k, cheap, "proxy_examples")}' for k in trials]
            preview = search(binary, log)
            assert preview['validated'] == ['baseline'], preview
            names = preview['gates']['promote']
            assert len(set(names)) == 9 and names[-1] == preview['gates']['explore']
            promoted = {k: score(k, full, 'proxy_examples') for k in names}
            b = search(binary, log + [f'{k} {v}' for k, v in promoted.items()])
            assert not b['gates']['promote']
            best = min(promoted[k] for k in b['validated'])
            totals['matches'] += best == optimum
            totals['regret'] += best - optimum
            totals['tasks'] += 1
        assert totals['proxy_examples'] < totals['full_examples']
        if label == 'representative':
            assert totals['matches'] == totals['tasks']
        else:
            assert totals['regret'] > 0
        print('fidelity', label, json.dumps(totals, sort_keys=True))


def criticism(binary):
    # Synthetic time/memory tradeoffs are frozen across both arms. All three
    # sorters pass the ordinary workload. Neither arm sees the final test set.
    sorters = {'unsigned': lambda xs: sorted(xs, key=lambda x: x % 256),
               'unique': lambda xs: sorted(set(xs)), 'general': sorted}
    training = [[3, 1, 2], [], [8, 4]]
    challenges = {'signed': [-1, 3], 'repeats': [1, 2, 1]}
    holdout = [[-x, 7, -x, 0] for x in range(2, 22)] + [[5, 1], []]
    time = {'unsigned': 1, 'unique': 2, 'general': 3}
    rows = ['metric time lower', 'metric memory lower']
    for name, fn in sorters.items():
        assert all(fn(xs) == sorted(xs) for xs in training)
        rows.append(f'{name} {time[name]} {4 - time[name]}')

    ordinary = search(binary, rows)
    controls = [f'#require {check}' for check in challenges]
    pending = search(binary, rows + controls)
    assert not pending['validated']
    for name, fn in sorters.items():
        for check, xs in challenges.items():
            outcome = 'pass' if fn(xs) == sorted(xs) else 'fail'
            controls.append(f'#challenge {name} {check} {outcome}')
    gated = search(binary, rows + controls)
    assert ordinary['archive'] == pending['archive'] == gated['archive']
    assert set(ordinary['validated']) == set(sorters)
    assert gated['validated'] == ['general'] and len(gated['gates']['failed']) == 2
    results = {}
    for label, report in [('ordinary', ordinary), ('challenge', gated)]:
        pick = min(report['validated'], key=time.get)
        correct = sum(sorters[pick](xs) == sorted(xs) for xs in holdout)
        results[label] = {'pick': pick, 'correct': correct, 'total': len(holdout)}
    assert results['ordinary']['correct'] < results['challenge']['correct'] == len(holdout)
    print('criticism', json.dumps(results, sort_keys=True))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', nargs='?', default='zig-out/bin/sairen')
    parser.add_argument('--case', choices=['fidelity', 'criticism'])
    args = parser.parse_args()
    if args.case != 'criticism':
        fidelity(args.binary)
    if args.case != 'fidelity':
        criticism(args.binary)
