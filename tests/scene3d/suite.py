#!/usr/bin/env python3
"""Differential tests for the scene3d executable and Blender oracle."""
import argparse
import copy
import hashlib
import json
import math
import random
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASE = ROOT / 'tests' / 'scene3d'
TOL_ABS, TOL_REL = 1e-6, 1e-5
TIMEOUT = 60


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fail(message):
    raise AssertionError(message)


def numeric(a, b):
    if isinstance(a, bool) or isinstance(b, bool) or not isinstance(a, (int, float)) or not isinstance(b, (int, float)):
        return False
    return math.isfinite(a) and math.isfinite(b) and abs(a - b) <= TOL_ABS + TOL_REL * max(abs(a), abs(b))


def compare(a, b, where='$'):
    if isinstance(a, dict) and isinstance(b, dict):
        if a.keys() != b.keys():
            return f'{where}: fields differ ({sorted(a)} vs {sorted(b)})'
        for key in a:
            error = compare(a[key], b[key], where + '.' + key)
            if error:
                return error
        return None
    if isinstance(a, list) and isinstance(b, list):
        if len(a) != len(b):
            return f'{where}: lengths differ'
        for i, (x, y) in enumerate(zip(a, b)):
            error = compare(x, y, f'{where}[{i}]')
            if error:
                return error
        return None
    if isinstance(a, float):
        return None if numeric(a, b) else f'{where}: {a!r} != {b!r}'
    return None if type(a) is type(b) and a == b else f'{where}: {a!r} != {b!r}'


def topology(reference, actual, where):
    """Only for small fixtures with unique vertex positions and no corner attributes."""
    expected = reference['vertices']
    if actual.keys() != reference.keys() or len(actual['vertices']) != len(expected):
        fail(f'{where}: mesh fields or vertex count differ')
    mapping = []
    for i, v in enumerate(actual['vertices']):
        matches = [j for j, point in enumerate(expected) if compare(point, v) is None]
        if len(matches) != 1:
            fail(f'{where}.vertices[{i}]: {v} has {len(matches)} reference matches')
        mapping.append(matches[0])
    if len(set(mapping)) != len(expected):
        fail(f'{where}: vertex correspondence is not bijective')

    def loops(m, ids, field):
        rows = []
        for indices in m[field]:
            if not indices or any(type(i) is not int or not 0 <= i < len(ids) for i in indices):
                fail(f'{where}.{field}: invalid indices {indices}')
            loop = [ids[i] for i in indices]
            # Allow a different first corner, never reverse a polygon.
            k = loop.index(min(loop))
            rows.append(loop[k:] + loop[:k])
        return sorted(rows)

    for field in ('edges', 'faces'):
        error = compare(loops(reference, range(len(expected)), field), loops(actual, mapping, field),
                        f'{where}.{field}')
        if error:
            fail(error)


def compare_case(name, reference, actual):
    if name not in ('primitives', 'edits', 'modifiers', 'radial', 'apply', 'join', 'objects', 'convert', 'parent_clear'):
        return compare(reference, actual)
    left, right = copy.deepcopy(reference), copy.deepcopy(actual)
    for ref, got in zip(left['results'], right['results']):
        # UV and attribute copies inside candidate mesh results are compared
        # exactly as their own top-level outputs.
        ref_mesh = {k: ref['mesh'][k] for k in ('vertices', 'edges', 'faces')}
        got_mesh = {k: got['mesh'][k] for k in ('vertices', 'edges', 'faces')}
        ref.pop('mesh')
        got.pop('mesh')
        topology(ref_mesh, got_mesh, f"{name}.{ref['id']}.mesh")
    return compare(left, right)


def load(path):
    return json.loads(path.read_text())


def run(command, timeout=TIMEOUT):
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        fail(f'timeout: {command!r}')


def result_from(proc, path):
    if proc.returncode:
        fail(f"command failed ({proc.returncode}): {proc.stderr.strip() or proc.stdout.strip()}\n"
             f"replay: {shlex.join(proc.args)}")
    if not path.is_file():
        fail(f'missing result: {path}')
    try:
        return load(path)
    except (ValueError, OSError) as exc:
        fail(f'invalid result {path}: {exc}')


def candidate(exe, case, out):
    proc = run([str(exe), 'run', str(case), '--out', str(out)])
    return result_from(proc, out / 'result.json')


def live(case, out):
    proc = run(['blender', '--background', '--factory-startup', '--disable-autoexec', '--offline-mode',
                '--python-exit-code', '1', '--python', str(BASE / 'oracle' / 'capture.py'), '--', str(case), str(out)])
    result = result_from(proc, out / 'result.json')
    manifest = load(out / 'manifest.json')
    return result, manifest


def validate_frozen(case, frozen_path, adapter):
    frozen = load(frozen_path)
    manifest = frozen['manifest']
    if manifest.get('case_sha256') != digest(case):
        fail(f'{case.name}: case hash mismatch')
    if manifest.get('adapter_sha256') != digest(adapter):
        fail(f'{case.name}: adapter hash mismatch')

    return frozen['artifact'], manifest


def error_check(exe, directory, ops, expected):
    with tempfile.TemporaryDirectory(dir=directory) as td:
        case = Path(td) / 'bad.json'
        case.write_text(json.dumps({'version': 1, 'operations': ops, 'inspect': []}))
        out = Path(td) / 'out'
        proc = run([str(exe), 'run', str(case), '--out', str(out)])
        try:
            payload = json.loads(proc.stderr)
        except ValueError:
            fail(f'expected JSON error {expected}, got {proc.stderr!r}')
        if proc.returncode == 0 or payload != expected:
            fail(f'expected error {expected}, got {proc.returncode}: {payload}')


def self_test():
    f = BASE / 'frozen' / 'asymmetric.json'
    actual = load(f)['artifact']
    if compare(actual, copy.deepcopy(actual)):
        fail('identical artifact rejected')
    controls = [
        ('vertices', lambda r: r['mesh']['vertices'][0].__setitem__(0, 10)),
        ('faces', lambda r: r['mesh']['faces'][0].reverse()),
        ('world_bounds', lambda r: r.pop('world_bounds')),
        ('world_matrix', lambda r: r['world_matrix'][0].__setitem__(0, 10)),
        ('vertices', lambda r: r['mesh']['vertices'][0].__setitem__(0, math.nan)),
        ('edges', lambda r: r['mesh']['edges'][0].__setitem__(0, 0.0000001)),
    ]
    for field, corrupt in controls:
        bad = copy.deepcopy(actual)
        corrupt(bad['results'][0])
        error = compare(actual, bad)
        if not error or field not in error:
            fail(f'negative control {field}: {error}')
    ref = actual['results'][0]['mesh']
    other = copy.deepcopy(ref)
    face = other['faces'][0]
    face.append(face.pop(0))
    topology(ref, other, 'rotated')
    face.reverse()
    try:
        topology(ref, other, 'reversed')
    except AssertionError as exc:
        if 'reversed.faces' not in str(exc):
            raise
    else:
        fail('topology comparator accepted reversed winding')
    print('self-test: 7 negative controls rejected')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('exe', nargs='?')
    parser.add_argument('--live', action='store_true')
    parser.add_argument('--self-test', action='store_true')
    args = parser.parse_args()
    self_test()
    if args.self_test:
        return
    if not args.exe:
        parser.error('PATH_TO_ZIG_EXE is required unless --self-test is used')
    exe = Path(args.exe).resolve()
    cases = sorted((BASE / 'cases').glob('*.json'))
    adapter = BASE / 'oracle' / 'capture.py'
    root = ROOT / 'zig-out' / 'scene3d'
    root.mkdir(parents=True, exist_ok=True)
    if not cases or {c.name for c in cases} != {f.name for f in (BASE / 'frozen').glob('*.json')}:
        fail('case and reference inventory mismatch')
    directory = Path(tempfile.mkdtemp(dir=root, prefix='replay-'))
    try:
        for case in cases:
            frozen, pinned = validate_frozen(case, BASE / 'frozen' / case.name, adapter)
            cand = candidate(exe, case, directory / case.stem / 'candidate')
            error = compare_case(case.stem, frozen, cand)
            if error:
                fail(f'{case.name} candidate vs frozen: {error}')
            if args.live:
                observed, manifest = live(case, directory / case.stem / 'blender')
                for key in ('build', 'blender', 'case_sha256', 'adapter_sha256'):
                    if manifest[key] != pinned[key]:
                        fail(f'{case.name}: live {key} differs from pinned value')
                for label, result in [('candidate', cand), ('frozen', frozen)]:
                    error = compare_case(case.stem, observed, result)
                    if error:
                        fail(f'{case.name} live vs {label}: {error}')
            print(case.stem + ': ok')
        cube = {'op': 'cube', 'id': 'x'}
        error_check(exe, directory, [cube, cube], {'error': 'DuplicateId', 'operation': 1})
        error_check(exe, directory, [{'op': 'transform', 'id': 'absent', 'location': [0, 0, 0]}],
                    {'error': 'MissingId', 'operation': 0})
        error_check(exe, directory, [dict(op="mesh", id="m", vertices=[], faces=[[0, 1, 2]])],
                    dict(error="InvalidFace", operation=0))
        error_check(exe, directory, [cube, dict(op="transform", id="x", quaternion=[0, 0, 0, 0])],
                    dict(error="InvalidQuaternion", operation=1))
        error_check(exe, directory, [dict(cube, radius=1)], dict(error="UnknownField", operation=0))
        error_check(exe, directory, [cube, dict(op="array", id="x", levels=4)],
                    dict(error="UnknownField", operation=1))
        error_check(exe, directory, [cube, dict(op="keyframe", id="x", frame=5)],
                    dict(error="EmptyKeyframe", operation=1))
        if args.live:
            holdouts(exe, directory)
    except Exception:
        print(f'Artifacts retained: {directory}', file=sys.stderr)
        raise
    shutil.rmtree(directory)


def holdouts(exe, directory):
    rng = random.Random(0x3D)
    for i in range(8):
        loc = [rng.uniform(-5, 5) for _ in range(3)]
        scale = [rng.uniform(-3, 3) for _ in range(3)]
        generated = {
            'version': 1,
            'operations': [
                {'op': 'cube', 'id': 'holdout', 'size': rng.uniform(.1, 4)},
                {'op': 'transform', 'id': 'holdout', 'location': loc, 'scale': scale,
                 'rotation': [rng.uniform(-3, 3) for _ in range(3)]},
            ],
            'inspect': [{'id': 'holdout', 'frame': 1,
                         'outputs': ['mesh', 'world_matrix', 'world_bounds']}],
        }
        path = directory / f'holdout-{i}'
        path.mkdir()
        case = path / 'case.json'
        case.write_text(json.dumps(generated))
        observed, _ = live(case, path / 'blender')
        error = compare(observed, candidate(exe, case, path / 'candidate'))
        if error:
            fail(f'holdout {i}: {error}')
    print('holdouts: 8 ok')


if __name__ == '__main__':
    try:
        main()
    except (AssertionError, OSError, KeyError, ValueError) as exc:
        print(f'FAIL: {exc}', file=sys.stderr)
        sys.exit(1)
