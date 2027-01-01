"""Live topology probes; no index-order, attribute or post-edit selection claims."""
import copy
from itertools import product
from pathlib import Path
import shlex
import shutil
import sys
import tempfile

from suite import BASE, ROOT, candidate, compare, digest, fail, load, result_from, run

CASE = BASE / 'profiles/mesh_edits.json'
ORACLE = BASE / 'oracle/mesh_edits.py'


def incidence(mesh, ids):
    # Only cyclic shifts are immaterial. A reversal changes winding.
    edges = sorted(sorted(ids[i] for i in edge) for edge in mesh['edges'])
    faces = []
    for face in mesh['faces']:
        loop = [ids[i] for i in face]
        k = loop.index(min(loop))
        faces.append(loop[k:] + loop[:k])
    return dict(edges=edges, faces=sorted(faces))


def check_mesh(ref, got, path):
    for mesh in (ref, got):
        if mesh.keys() != {'vertices', 'edges', 'faces'}:
            fail(f'{path}: unexpected mesh fields {mesh.keys()}')
        for field in mesh:
            if len(mesh[field]) != len(ref[field]):
                fail(f'{path}.{field}: expected {len(ref[field])} rows, got {len(mesh[field])}')
        for field in ('edges', 'faces'):
            for row in mesh[field]:
                if (any(type(i) is not int or not 0 <= i < len(mesh['vertices']) for i in row)
                        or (len(row) != 2 if field == 'edges' else len(row) < 3)):
                    fail(f'{path}.{field}: invalid indices {row}')

    # Split and duplicate introduce coincident vertices. Try every compatible
    # bijection on these tiny meshes, requiring one mapping for ALL incidence.
    expected = ref['vertices']
    choices = []
    for i, point in enumerate(got['vertices']):
        matches = [j for j, v in enumerate(expected) if compare(v, point) is None]
        if not matches:
            fail(f'{path}.vertices[{i}]: {point} unmatched in {expected}')
        choices.append(matches)
    target = incidence(ref, range(len(expected)))
    error = f'{path}.vertices: no bijection'
    for ids in product(*choices):
        if len(set(ids)) != len(ids):
            continue
        error = compare(target, incidence(got, ids), path)
        if not error:
            if not expected:
                return 0
            return max(abs(a - b) for j, point in zip(ids, got['vertices'], strict=True)
                       for a, b in zip(expected[j], point, strict=True))
    fail(error)


def check(reference, actual):
    left, right = copy.deepcopy(reference), copy.deepcopy(actual)
    maximum = 0
    for ref, got in zip(left['results'], right['results'], strict=True):
        path = f"{ref['id']}@{ref['frame']}"
        if 'mesh' not in got:
            fail(f'{path}.mesh: missing')
        maximum = max(maximum, check_mesh(ref.pop('mesh'), got.pop('mesh'), path + '.mesh'))
    error = compare(left, right)
    if error:
        fail(error)
    return maximum


def controls(reference):
    check(reference, reference)
    for field in ('faces', 'vertices', 'edges', 'counts'):
        altered = copy.deepcopy(reference)
        row = altered['results'][0]
        mesh = row['mesh']
        if field == 'faces':
            mesh['faces'][0].reverse()
        elif field == 'vertices':
            mesh['vertices'][0][0] += 0.1
        elif field == 'edges':
            mesh['edges'][0] = mesh['edges'][1]
        else:
            del row['counts']
        try:
            check(reference, altered)
        except AssertionError as exc:
            if field not in str(exc):
                raise
        else:
            fail(f'accepted corrupted {field}')


def main(exe):
    output = ROOT / 'zig-out/scene3d'
    output.mkdir(parents=True, exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix='mesh_edits-', dir=output))
    try:
        job_hash = digest(CASE)
        actual = candidate(exe, CASE, folder / 'native')
        if digest(CASE) != job_hash:
            fail('candidate modified case')
        dest = folder / 'reference.json'
        proc = run(['blender', '-b', '--factory-startup', '--disable-autoexec', '--offline-mode',
                    '--python-exit-code', '1', '--python', str(ORACLE), '--', str(CASE), str(dest)])
        report = result_from(proc, dest)
        pinned = load(BASE / 'frozen/identity.json')['manifest']
        build = report['blender'], report['build']
        if build != (pinned['blender'], pinned['build']):
            fail(f'unexpected Blender version/build: {build}')
        reference = report['artifact']
        controls(reference)
        maximum = check(reference, actual)
        print(f'mesh_edits: {len(reference["results"])} live Blender {build} probes passed, '
              f'max coordinate error {maximum:g}; four negative controls rejected')
    except Exception:
        print(f'artifacts: {folder}; replay: {shlex.join([sys.executable, *sys.argv])}', file=sys.stderr)
        raise
    shutil.rmtree(folder)


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
