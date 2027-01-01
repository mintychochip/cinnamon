#!/usr/bin/env python3
"""Integration tests for `sairen --sairen-tool tradeoff` (`m.tradeoff`).

Exercises CLI invocation, verdicts, noise bands, weights, correlation
deduplication, 3-cycle dominance protection, chart capping, option parsing,
and error handling with no model or network calls.
"""
from pathlib import Path
import json
import os
import re
import subprocess
import sys
import tempfile


def find_binary():
    raw = os.environ.get('SAIREN_BIN') or (
        sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/sairen'
    )
    return str(Path(raw).resolve())


def run_tradeoff(binary, *args, stdin_text=None):
    return subprocess.run(
        [binary, '--sairen-tool', 'tradeoff', *args],
        input=stdin_text,
        capture_output=True,
        text=True,
        timeout=30,
    )


def assert_ok(res, label):
    assert res.returncode == 0, (
        f'{label}: expected exit 0, got {res.returncode}\n'
        f'stdout:\n{res.stdout}\nstderr:\n{res.stderr}'
    )
    return res.stdout


def assert_fail(res, label):
    assert res.returncode != 0, (
        f'{label}: expected non-zero exit, got 0\n'
        f'stdout:\n{res.stdout}\nstderr:\n{res.stderr}'
    )
    return (res.stdout + res.stderr).strip()


def extract_charts(output):
    charts = []
    for block in re.findall(r'```chart\n(.*?)\n```', output, flags=re.DOTALL):
        headers = {}
        rows = []
        for line in block.splitlines():
            key_val = re.match(r'^(title|unit|better):\s*(.*)$', line)
            if key_val and not rows:
                headers[key_val.group(1)] = key_val.group(2)
            elif re.match(r'^[^:\s]+:\s+\S+', line):
                rows.append(line)
        charts.append((headers, rows))
    return charts


def correlation_note_lines(output):
    return [line for line in output.splitlines() if 'correlation note:' in line]


def main():
    binary = find_binary()

    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)

        # 1. Stdin (implicit), `-` stdin, and file-path invocation.
        basic = (
            'metric latency lower ms\n'
            'baseline 100±2\n'
            'exp1 80±1 ref=autoresearch/p-exp1 note=faster loop\n'
        )
        out_stdin = assert_ok(run_tradeoff(binary, stdin_text=basic), 'implicit stdin')
        out_dash = assert_ok(run_tradeoff(binary, '-', stdin_text=basic), 'dash stdin')
        data_file = root / 'autoresearch.metrics'
        data_file.write_text(basic, encoding='utf-8')
        out_file = assert_ok(run_tradeoff(binary, str(data_file)), 'file path')
        assert out_stdin == out_dash == out_file, (
            f'stdin / - / file outputs differed:\n{out_stdin}\n---\n{out_dash}\n---\n{out_file}'
        )
        assert 'verdict: keep exp1' in out_stdin, out_stdin
        assert '[autoresearch/p-exp1]' in out_stdin, out_stdin
        print('ok stdin, dash, and file-path invocation')

        journal = basic + (
            '#trial broken baseline try indexing\n#result broken failed wrong answer\n'
            '#trial mix baseline,exp1 try both\nmix 95\n#result mix dropped\n'
            '#trial next exp1 try again\n'
        )
        records = json.loads(assert_ok(run_tradeoff(binary, '--history', stdin_text=journal), 'history'))
        assert [r['status'] for r in records] == ['measured', 'measured', 'failed', 'dropped', 'pending']
        assert records[1]['parents'] == [] and records[2]['row'] is None
        assert records[3]['parents'] == ['baseline', 'exp1']
        for bad in ['#trial bad next unknown', '#result next kept', '#result mix kept', 'broken 50']:
            assert_fail(run_tradeoff(binary, stdin_text=journal + bad), bad)
        assert_fail(run_tradeoff(binary, '--history', '--charts', stdin_text=journal), 'mixed modes')
        print('ok trial history, legacy rows and invalid transitions')

        def search(log):
            return json.loads(assert_ok(run_tradeoff(binary, '--search', stdin_text=log), 'search'))

        mesh = ('metric time lower\nbaseline 50\n#axis run cold warm\n#axis size s l\n'
                '#point baseline 0\n#require unicode\n#challenge baseline unicode pass\n')
        plan = search(mesh)
        assert plan['next_id'] == 1 and [c['value'] for c in plan['config']] == ['cold', 'l']
        for bad in ('#point unknown 1', '#point baseline 2', '#axis size a b', '#budget 0',
                    '#policy unknown', '#trial bad baseline x\n#point bad 0', '#sample baseline 50'):
            assert_fail(run_tradeoff(binary, '--search', stdin_text=mesh + bad), bad)
        log = mesh + '#trial fast baseline batch\n#point fast 1\n'
        assert search(log)['pending'] == ['fast']
        log += 'fast 10\n#challenge fast unicode fail\n'
        assert search(log)['status'] == 'PENDING'
        charts = assert_ok(run_tradeoff(binary, '--charts', stdin_text=log), 'challenge')
        assert 'verdict: drop fast' in charts and 'recommended: baseline' in charts, charts
        log += '#result fast dropped\n#trial other baseline cache\n#point other 2\n#result other failed build\n'
        assert search(log)['next_id'] == 3 and search(log + '#budget 3')['status'] == 'BUDGET'
        log += '#trial last baseline both\n#point last 3\nlast 5\n#challenge last unicode pass\n#result last dropped\n'
        plan = search(log)
        assert plan['status'] == 'EXHAUSTED' and plan['measured'] == 3 and plan['attempted'] == 4
        assert plan['archive'] == ['last'] and plan['validated'] == ['baseline'], plan
        batch = mesh + '#fidelity lower 0.2\n#proxy p 1\n#point p 1\n#proxy q 2\n#point q 2\n#proxy r 3\n#point r 3\n'
        for _ in range(2):
            name = search(batch)['promote']
            batch += f'#trial {name} baseline test\n#result {name} failed build\n'
        assert search(batch)['status'] == 'SCREENED'
        print('ok finite search replay, protected fallback and proxy promotion')

        # 2. Multi-metric keep / frontier / drop / over-limit verdicts and dominates:.
        pareto = (
            '# parser benchmarks\n'
            'metric latency lower ms max=150\n'
            'metric memory lower MB max=64\n'
            'metric accuracy higher % min=95\n'
            'baseline 142.0±3.1 28.0±0.5 96.2±0.1\n'
            'exp1 98.2±1.5 38.0±0.6 96.1±0.1 ref=autoresearch/p-exp1 note=simd scan\n'
            'exp2 110.0±2.0 28.4±0.5 96.5±0.1 ref=autoresearch/p-exp2 note=compact table\n'
            'exp3 115.0±2.0 31.0±0.5 96.1±0.1 note=dominated\n'
            'exp4 90.0±1.0 70.0±1.0 96.3±0.1 note=too much RAM\n'
        )
        out_keep = assert_ok(
            run_tradeoff(binary, '--check', 'exp2', stdin_text=pareto), 'pareto keep'
        )
        assert 'verdict: keep exp2' in out_keep, out_keep
        assert 'dominates: baseline, exp3' in out_keep, out_keep
        assert 'dropped:' in out_keep, out_keep
        assert '- exp3: dominated by exp2' in out_keep, out_keep
        assert '- exp4: over limit (memory 70.0 > 64 MB)' in out_keep, out_keep
        assert 'recommended: exp2' in out_keep, out_keep

        out_frontier = assert_ok(
            run_tradeoff(binary, '--check', 'exp1', stdin_text=pareto), 'pareto frontier'
        )
        assert 'verdict: frontier exp1' in out_frontier, out_frontier

        out_dom = assert_ok(
            run_tradeoff(binary, '--check', 'exp3', stdin_text=pareto), 'pareto drop dominated'
        )
        assert 'verdict: drop exp3 (dominated by exp2)' in out_dom, out_dom

        out_over = assert_ok(
            run_tradeoff(binary, '--check', 'exp4', stdin_text=pareto), 'pareto drop over-limit'
        )
        assert 'verdict: drop exp4 (over limit:' in out_over, out_over
        print('ok multi-metric keep / frontier / drop / over-limit and dominates')

        # 3. Noise-band ties (± and +-) and near-limit hint.
        noise_pm = (
            'metric time lower ms\n'
            'baseline 100.0±3.0\n'
            'jitter 98.0±2.0\n'
        )
        noise_ascii = (
            'metric time lower ms\n'
            'baseline 100.0+-3.0\n'
            'jitter 98.0+-2.0\n'
        )
        out_pm = assert_ok(run_tradeoff(binary, '--check', 'jitter', stdin_text=noise_pm), 'noise ±')
        out_ascii = assert_ok(
            run_tradeoff(binary, '--check', 'jitter', stdin_text=noise_ascii), 'noise +-'
        )
        assert 'verdict: drop jitter' in out_pm, out_pm
        assert 'within noise of baseline' in out_pm, out_pm
        assert 'verdict: drop jitter' in out_ascii, out_ascii
        assert 'within noise of baseline' in out_ascii, out_ascii

        near_limit = (
            'metric latency lower ms max=100\n'
            'metric accuracy higher % min=95\n'
            'baseline 90±1 96±0.2\n'
            'near_max 100.5±1.0 96±0.2\n'
            'near_min 90±1 94.6±0.5\n'
        )
        out_nmax = assert_ok(
            run_tradeoff(binary, '--check', 'near_max', stdin_text=near_limit), 'near max limit'
        )
        out_nmin = assert_ok(
            run_tradeoff(binary, '--check', 'near_min', stdin_text=near_limit), 'near min limit'
        )
        assert 'verdict: drop near_max' in out_nmax and 'within noise of limit' in out_nmax, out_nmax
        assert 'verdict: drop near_min' in out_nmin and 'within noise of limit' in out_nmin, out_nmin
        print('ok noise-band ties (± and +-) and near-limit hint')

        # 4. weight= promotes a tradeoff candidate to keep and suppresses preference note:.
        weighted = (
            'metric latency lower ms weight=4\n'
            'metric memory lower MB weight=1\n'
            'baseline 100±2 20±1\n'
            'fast 60±1 28±1 ref=autoresearch/p-fast\n'
            'lean 95±1 18±1 ref=autoresearch/p-lean\n'
        )
        out_weighted = assert_ok(
            run_tradeoff(binary, '--check', 'fast', stdin_text=weighted), 'weighted keep'
        )
        assert 'verdict: keep fast (leads weighted objective' in out_weighted, out_weighted
        assert 'recommended: fast [autoresearch/p-fast]' in out_weighted, out_weighted
        assert 'preference note:' not in out_weighted, out_weighted
        print('ok weight= promotes tradeoff to keep and suppresses preference note')

        # 5. Correlation deduplication with >= 4 eligible vs none with only 3 eligible.
        corr3 = (
            'metric latency lower ms max=150\n'
            'metric memory lower MB max=64\n'
            'metric throughput higher req/s\n'
            'baseline 142.0±3.1 28.0±0.5 720±15\n'
            'exp1 98.2±1.5 38.0±0.6 1050±20 ref=autoresearch/r-exp1 note=simd scan\n'
            'exp2 110.0±2.0 28.4±0.5 940±18 ref=autoresearch/r-exp2 note=compact table\n'
        )
        out_corr3 = assert_ok(run_tradeoff(binary, stdin_text=corr3), 'correlation n=3')
        assert not correlation_note_lines(out_corr3), out_corr3
        assert 'correlation-adjusted' not in out_corr3, out_corr3

        corr4 = corr3 + 'exp3 115.0±2.0 31.0±0.5 890±15 note=naive cache\n'
        out_corr4 = assert_ok(run_tradeoff(binary, stdin_text=corr4), 'correlation n=4')
        assert correlation_note_lines(out_corr4), out_corr4
        assert 'correlation-adjusted' in out_corr4, out_corr4
        assert 'latency and throughput' in '\n'.join(correlation_note_lines(out_corr4)), out_corr4
        print('ok correlation deduplication threshold (n=3 none, n>=4 active)')

        # 6. Over-limit outlier must not skew correlation.
        # Among the 4 eligible candidates, (a, b) is a square -> r(a, b) = 0.0,
        # while (a, c) and (b, c) have negative correlation.
        # Including `bad (500, 500, 10)` would push r(a, b) to ~0.999.
        outlier_corr = (
            'metric a lower max=100\n'
            'metric b lower max=100\n'
            'metric c lower max=100\n'
            'baseline 10 10 40\n'
            'c1 10 30 30\n'
            'c2 30 10 20\n'
            'c3 30 30 10\n'
            'bad 500 500 10 note=over-limit outlier\n'
        )
        out_outlier = assert_ok(run_tradeoff(binary, stdin_text=outlier_corr), 'outlier correlation')
        assert '- bad: over limit' in out_outlier, out_outlier
        assert not correlation_note_lines(out_outlier), out_outlier
        assert 'correlation-adjusted' not in out_outlier, out_outlier
        print('ok over-limit outlier does not skew correlation')

        # 7. Multiple correlated pairs are all shown in correlation note:.
        multi_corr = (
            'metric a lower\n'
            'metric b lower\n'
            'metric c lower\n'
            'metric d lower\n'
            'baseline 10 10 100 100\n'
            'c1 20 20 80 80\n'
            'c2 30 30 60 60\n'
            'c3 40 40 40 40\n'
        )
        out_mcorr = assert_ok(run_tradeoff(binary, stdin_text=multi_corr), 'multiple correlated pairs')
        corr_lines = '\n'.join(correlation_note_lines(out_mcorr))
        assert corr_lines, out_mcorr
        assert 'a and b' in corr_lines and 'c and d' in corr_lines, out_mcorr
        print('ok multiple correlated pairs all shown in correlation note')

        # 8. 3-cycle noise dominance guard keeps eligible candidates on the frontier with cycle note:.
        cycle = (
            'metric a lower\n'
            'metric b lower\n'
            'metric c lower\n'
            'baseline 10±0 13±5 12±1\n'
            'exp1 12±1 10±0 13±5\n'
            'exp2 13±5 12±1 10±0\n'
        )
        out_cycle = assert_ok(run_tradeoff(binary, stdin_text=cycle), '3-cycle guard')
        assert 'cycle note:' in out_cycle, out_cycle
        frontier_part = out_cycle.split('frontier:', 1)[1].split('\ndropped:', 1)[0]
        frontier_part = frontier_part.split('\nrecommended:', 1)[0]
        for name in ('baseline', 'exp1', 'exp2'):
            assert f'- {name}' in frontier_part, out_cycle
        print('ok 3-cycle noise dominance guard keeps candidates on frontier')

        # 9. >40 candidates with --charts retains baseline, recommended, frontier and prints 40 of N note.
        chart_lines = [
            'metric latency lower ms',
            'metric memory lower MB',
            'baseline 100 50',
        ]
        for i in range(1, 43):
            chart_lines.append(f'exp{i} {120 + i} {60 + i}')
        chart_lines.append('fast 60 60 ref=autoresearch/p-fast')
        chart_lines.append('balanced 70 40 ref=autoresearch/p-balanced')
        chart_input = '\n'.join(chart_lines) + '\n'
        out_charts = assert_ok(
            run_tradeoff(binary, '--charts', stdin_text=chart_input), '45 candidates --charts'
        )
        charts = extract_charts(out_charts)
        assert len(charts) == 2, f'expected 2 charts, got {len(charts)}\n{out_charts}'
        assert '40 of 45' in out_charts, out_charts
        for headers, rows in charts:
            assert len(rows) == 40, (headers, len(rows), rows[:5], rows[-5:])
            assert rows[0].startswith('baseline:'), rows[0]
            assert any(r.startswith('fast:') for r in rows), rows
            assert any(r.startswith('balanced:') for r in rows), rows
        print('ok >40 candidates --charts retains baseline, recommended, frontier with 40 of 45 note')

        # 10. Order-independent ref= after note=.
        order_indep = (
            'metric latency lower ms\n'
            'metric memory lower MB\n'
            'baseline 100 30\n'
            'exp1 80 35 note=simd scan ref=autoresearch/p-exp1\n'
        )
        out_order = assert_ok(run_tradeoff(binary, stdin_text=order_indep), 'ref= after note=')
        assert 'exp1 [autoresearch/p-exp1]' in out_order, out_order
        assert '— simd scan' in out_order, out_order
        assert '— simd scan ref=' not in out_order, out_order
        print('ok order-independent ref= after note=')

        # 11. --current and --check flags.
        cc = (
            'metric latency lower ms\n'
            'metric memory lower MB\n'
            'baseline 100±1 30±1\n'
            'exp1 90±1 32±1\n'
            'exp2 80±1 31±1\n'
        )
        out_cc = assert_ok(
            run_tradeoff(binary, '--current', 'exp1', '--check', 'exp2', stdin_text=cc),
            '--current and --check',
        )
        assert 'verdict: keep exp2' in out_cc, out_cc
        assert 'latency' in out_cc and 'memory' not in out_cc.split('\n', 1)[0], out_cc

        cc_same = (
            'metric latency lower ms\n'
            'metric memory lower MB\n'
            'baseline 100±1 30±1\n'
            'exp1 80±1 32±1\n'
        )
        out_same = assert_ok(
            run_tradeoff(binary, '--current', 'exp1', '--check', 'exp1', stdin_text=cc_same),
            '--current == --check',
        )
        assert 'verdict: keep exp1 (is current)' in out_same, out_same
        print('ok --current and --check flags')

        # 12. Error exit codes for invalid invocations and inputs.
        bad_cases = [
            ('missing file', (str(root / 'does-not-exist.metrics'),), None),
            ('unknown flag', ('--unknown-flag',), basic),
            ('no metrics', (), 'baseline 1 2\n'),
            ('no candidates', (), 'metric a lower\n'),
            ('wrong column count', (), 'metric a lower\nmetric b lower\nbaseline 1\n'),
            ('bad bounds', (), 'metric a lower min=10 max=5\nbaseline 7\n'),
            ('negative noise ±', (), 'metric a lower\nbaseline 7±-1\n'),
            ('negative noise +-', (), 'metric a lower\nbaseline 7+--1\n'),
        ]
        for label, args, stdin_text in bad_cases:
            msg = assert_fail(run_tradeoff(binary, *args, stdin_text=stdin_text), label)
            assert msg, f'{label}: expected an error message'
        print('ok error exit codes for invalid files, flags, and inputs')


if __name__ == '__main__':
    main()
