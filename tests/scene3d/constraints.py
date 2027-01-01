"""Live differential for static world-space constraints on unparented objects."""
from copy import deepcopy
from pathlib import Path
import shutil
import sys
import tempfile

from suite import BASE, ROOT, candidate, compare, error_check, fail, load, result_from, run

CASE = BASE / 'profiles/constraints.json'


def capture(dest):
    proc = run(['blender', '--background', '--factory-startup', '--disable-autoexec', '--offline-mode',
                '--python-exit-code', '1', '--python', str(BASE / 'oracle/constraints.py'),
                '--', str(CASE), str(dest)])
    ref = result_from(proc, dest)
    pin = load(BASE / 'frozen/identity.json')['manifest']
    for key in ('blender', 'build'):
        if ref[key] != pin[key]:
            fail(f'expected {key} {pin[key]}, got {ref[key]}')
    return ref['artifact']


def main(exe):
    output = ROOT / 'zig-out/scene3d'
    output.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(prefix='constraints-', dir=output))
    try:
        actual = candidate(exe, CASE, root / 'native')
        for kind in ('copy_rotation', 'copy_transforms', 'child_of', 'track_to'):
            ops = [dict(op='cube', id='a'), dict(op='cube', id='b'),
                   dict(op='constraint', kind=kind, id='a', target='b', influence=0.5)]
            error_check(exe, root, ops, dict(error='UnsupportedInfluence', operation=2))
        ref = capture(root / 'first.json')
        replay = capture(root / 'second.json')
        for label, result in [('reference replay', replay), ('native', actual)]:
            diff = compare(ref, result)
            if diff:
                fail(f'{label}: {diff}')
        damaged = deepcopy(ref)
        damaged['results'][0]['world_matrix'][1][0] += 0.1
        diff = compare(ref, damaged)
        if not diff or not diff.startswith('$.results[0].world_matrix[1][0]:'):
            fail(f'wrong matrix negative control result: {diff}')
    except Exception:
        print(f'Inspect {root}')
        raise
    shutil.rmtree(root)
    print(f"constraints: {len(ref['results'])} Blender world matrices, replay and negative controls passed")


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
