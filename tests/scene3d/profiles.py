"""Run concrete feature profiles. Local invariants are not Blender parity claims."""
import argparse
import math
from pathlib import Path
import shutil
import subprocess
import tempfile

from copy import deepcopy

from suite import BASE, ROOT, candidate, compare, compare_case, error_check, load
from workflow import check, close, png, run


def _edit_layers_canon(row, mapping):
    # Vertex numbering and face order differ across backends. Positions
    # are unique in this case, so rewrite everything in reference ids
    # and compare oriented loops carrying their UVs and corner values.
    mesh = row['mesh']
    uvs = mesh.get('uvs', row.get('uvs'))
    attrs = mesh.get('attributes', row.get('attributes'))
    check(compare(uvs, row['uvs']) is None and compare(attrs, row['attributes']) is None,
          'edit_layers: layer paths disagree')
    by_domain = {domain: {a['name']: a['values'] for a in attrs if a['domain'] == domain}
                 for domain in ('point', 'face', 'corner')}
    points = [None] * len(mapping)
    for got, ref in enumerate(mapping):
        points[ref] = [mesh['vertices'][got]] + [by_domain['point'][n][got] for n in sorted(by_domain['point'])]
    faces, k = [], 0
    for fi, face in enumerate(mesh['faces']):
        loop = [[mapping[v], uvs[k + j]] + [by_domain['corner'][n][k + j] for n in sorted(by_domain['corner'])]
                for j, v in enumerate(face)]
        k += len(face)
        m = min(range(len(loop)), key=lambda t: loop[t][0])
        faces.append([[by_domain['face'][n][fi] for n in sorted(by_domain['face'])], loop[m:] + loop[:m]])
    check(k == len(uvs), 'edit_layers: uv count')
    return dict(id=row['id'], frame=row['frame'], counts=row['counts'], points=points,
                edges=sorted(sorted(mapping[v] for v in edge) for edge in mesh['edges']),
                faces=sorted(faces))


def edit_layers_rows(expected, got):
    """Canonical (reference, actual) row pairs for the edit_layers profile."""
    left, right = deepcopy(expected), deepcopy(got)
    rows = []
    for ref_row, got_row in zip(left['results'], right['results'], strict=True):
        exp_points = ref_row['mesh']['vertices']
        mapping = []
        for point in got_row['mesh']['vertices']:
            hits = [j for j, other in enumerate(exp_points) if compare(other, point) is None]
            check(len(hits) == 1, f'edit_layers: vertex {point} matches {len(hits)}')
            mapping.append(hits[0])
        check(sorted(mapping) == list(range(len(exp_points))), 'edit_layers: not a bijection')
        rows.append((_edit_layers_canon(ref_row, list(range(len(exp_points)))),
                     _edit_layers_canon(got_row, mapping)))
    return rows


def check_frozen(case, actual, out, live):
    from copy import deepcopy
    from suite import compare, validate_frozen

    frozen, pinned = validate_frozen(case, BASE / 'frozen/profiles' / case.name,
                                     BASE / 'oracle' / (case.stem + '.py'))
    identity = load(BASE / 'frozen/identity.json')['manifest']
    check(all(pinned[k] == identity[k] for k in ('blender', 'build')), f'{case}: wrong frozen build')
    if case.stem == 'linked':
        import linked
        linked.controls(frozen)
        return linked.check(frozen, actual)
    if case.stem == 'mesh_edits':
        import mesh_edits
        mesh_edits.controls(frozen)
        return mesh_edits.check(frozen, actual)
    if case.stem in ('edit_layers', 'edit_select', 'edit_region', 'edit_rinset', 'edit_bevel'):
        aligned = edit_layers_rows
        references = [frozen]
        if live:
            path = out / 'blender.json'
            blender(case.stem + '.py', case, path)
            capture = load(path)
            check(all(capture[k] == identity[k] for k in ('blender', 'build')), 'wrong edit_layers build')
            references.append(capture['artifact'])
        for expected in references:
            for ref, got in aligned(expected, actual):
                diff = compare(ref, got)
                check(not diff, f'edit_layers: {diff}')
        bad = deepcopy(actual)
        bad['results'][0]['mesh']['uvs'][0][0] += .5
        bad['results'][0]['uvs'][0][0] += .5
        rejected = False
        try:
            for ref, got in aligned(frozen, bad):
                rejected = rejected or compare(ref, got) is not None
        except AssertionError:
            rejected = True
        check(rejected, 'accepted corrupt edited corner UV')
        return
    if case.stem == 'ngon':
        def norm(doc):
            doc = deepcopy(doc)
            for row in doc['results']:
                mesh = row['mesh']
                uvs = mesh.pop('uvs', None)
                if 'uvs' in row:
                    check(uvs is None or compare(uvs, row['uvs']) is None, 'ngon: uv paths disagree')
                    uvs = row.pop('uvs')
                faces, k = [], 0
                for face in mesh['faces']:
                    loop = [[v, uvs[k + j]] for j, v in enumerate(face)]
                    k += len(face)
                    m = min(range(len(loop)), key=lambda t: loop[t][0])
                    faces.append(loop[m:] + loop[:m])
                check(k == len(uvs), 'ngon: uv count')
                # Face order for triangles split from one n-gon is unspecified;
                # oriented corner loops with their UVs are the comparison.
                mesh['faces'] = sorted(faces)
                mesh['edges'] = sorted(sorted(edge) for edge in mesh['edges'])
            return doc

        references = [frozen]
        if live:
            path = out / 'blender.json'
            blender('ngon.py', case, path)
            capture = load(path)
            check(all(capture[k] == identity[k] for k in ('blender', 'build')), 'wrong ngon build')
            references.append(capture['artifact'])
        for expected in references:
            diff = compare(norm(expected), norm(actual))
            check(not diff, f'ngon: {diff}')
        bad = deepcopy(actual)
        row = bad['results'][0]
        for holder in (row, row['mesh']):
            if 'uvs' in holder:
                holder['uvs'][0][0] += .5
        check(compare(norm(frozen), norm(bad)), 'accepted corrupt n-gon corner UV')
        return
    if case.stem == 'surfaces':
        import mesh_edits
        refs = [frozen]
        if live:
            path = out / 'blender.json'
            blender('surfaces.py', case, path)
            capture = load(path)
            check(all(capture[k] == identity[k] for k in ('blender', 'build')), 'wrong surfaces build')
            refs.append(capture['artifact'])
        for reference in refs:
            expected, got = deepcopy(reference), deepcopy(actual)
            for left, right in zip(expected['results'], got['results'], strict=True):
                if left['id'] == 'patch':
                    # Mask keeps the point order, so check weights against indexed positions.
                    for row in (left, right):
                        row['weights'] = row['mesh'].pop('attributes')
                        row['positions'] = row['mesh']['vertices']
            mesh_edits.check(expected, got)
        return
    if case.stem == 'constraints':
        diff = compare(frozen, actual)
        return check(not diff, f'{case}: {diff}')
    references = [(frozen, pinned)]
    if live:
        path = out / 'blender.json'
        blender('triangulate.py', case, path)
        capture = load(path)
        references.append((capture['artifact'], capture))
    for expected, metadata in references:
        check(all(metadata[k] == identity[k] for k in ('blender', 'build')), 'wrong triangulation reference')
        # Edge orientation/order alone is unspecified. Check exact face slots,
        # loop starts and the UVs at both inspection paths, including seams.
        for row in expected['results']:
            mesh = row['mesh']
            mesh['edges'] = sorted(sorted(edge) for edge in mesh['edges'])
            mesh['uvs'] = row['uvs']
        diff = compare(expected, actual)
        check(not diff, f'triangulate: {diff}')
    bad = deepcopy(actual)
    bad['results'][0]['mesh']['uvs'][1][0] += .5
    check('mesh.uvs[1][0]' in (compare(frozen, bad) or ''), 'accepted corrupt corner UV')


def verify_profile(name, rows):
    if name == 'animation':
        close(rows[1]['mesh']['vertices'][2], [2, 2, 2.25], 'shape key')
        close(rows[2]['mesh']['vertices'][2], [2, 2, .75], 'shape key seek')
        close(rows[1]['world_matrix'][0][3], 2, 'location limit')
    elif name == 'armature':
        close(rows[-1]['mesh']['vertices'][2], [1, 1, 0], 'elbow')
    elif name == 'cloth':
        verts = rows[1]['mesh']['vertices']
        close(verts[0], [-1, -1, 0], 'left pin')
        close(verts[8], [1, -1, 0], 'right pin')
        check(min(p[2] for p in verts) >= -1.50001, 'cloth through floor')
        check(all(math.dist(p, [0, 0, -.8]) >= .49999 for p in verts), 'cloth through sphere')
        check(rows[1]['world_bounds'][0][2] < rows[2]['world_bounds'][0][2] < 0, 'cloth seek')
    elif name == 'collection':
        check([r['counts']['faces'] for r in rows] == [26, 26, 6], 'linked edits and independent copy')
    elif name == 'curve':
        check(rows[0]['counts'] == dict(vertices=100, edges=196, faces=98), 'curve sweep')
    elif name == 'rigid_body':
        close(rows[1]['world_bounds'][0][2], 0, 'crate on floor')
        check(0 <= rows[3]['world_bounds'][0][2] < rows[2]['world_bounds'][0][2], 'falling sphere')
    elif name == 'liquid':
        check(len(rows[1]['mesh']['vertices']) == 27 and len(rows[1]['attributes']) >= 3, 'liquid particles')
        check(0 <= rows[1]['world_bounds'][0][2] < rows[2]['world_bounds'][0][2] < .4, 'liquid fall')
    elif name == 'nla':
        close([r['world_matrix'][0][3] for r in rows], [2, 4, 0, 8, 8], 'NLA clip loop')
        close([r['world_matrix'][2][2] for r in rows[-2:]], [2, 1], 'NLA scale')
    elif name == 'particles':
        check([r['counts']['vertices'] for r in rows] == [64, 0, 64, 840], 'lifetime / hair tubes')
        close(rows[0]['world_bounds'][1][2], 2, 'emitter velocity')
    elif name == 'paint':
        close([p[2] for p in rows[0]['mesh']['vertices']], [0, .75, 1] * 2, 'weight deformation')
    elif name == 'field':
        check(rows[0]['volume'] > 0 and rows[0]['counts']['faces'] > 100, 'isosurface')
    elif name == 'generate':
        check([r['counts']['faces'] for r in rows[:5]] == [8, 4, 8, 1, 6], 'generated geometry')
    elif name == 'uv':
        check(len(rows[0]['uvs']) == 12 and len(rows[1]['uvs']) == 24, 'UV charts')
        check(all(0 <= x <= 1 for pair in rows[1]['uvs'] for x in pair), 'packed box UVs')
    elif name == 'strokes':
        check(rows[0]['counts']['faces'] == 13, 'stroke geometry')
        check(rows[0]['mesh'] != rows[2]['mesh'] != rows[1]['mesh'], 'stroke interpolation')
    elif name == 'nodes':
        for row in rows:
            check(len(row['mesh']['vertices']) == 648 and len(row['mesh']['faces']) == 486, 'node instances')
        check(rows[0]['mesh']['vertices'] != rows[1]['mesh']['vertices'], 'animated field')
    elif name == 'shrinkwrap':
        close(rows[2]['mesh']['vertices'][0], [0, 0, 1.1], 'negative projection')
        close(rows[2]['mesh']['vertices'][2], [4, -3, 1], 'projection miss')
        close(rows[3]['mesh']['vertices'][0], [0, 0, 2.1], 'moving wrap target')
        close(rows[0]['mesh']['vertices'][3], [1, -2, 0], 'zero weight')
    elif name == 'sculpt':
        check(rows[0]['world_bounds'][1][2] > .1, 'sculpt stroke')
    elif name == 'topology':
        close(rows[1]['volume'], 1/6, 'capped shell')
        check(rows[0]['counts']['vertices'] == 5 and len(rows[0]['uvs']) == 12, 'welded tile')
    elif name == 'deform':
        check(rows[0]['mesh']['vertices'] != rows[1]['mesh']['vertices'], 'wave')


def blender(script, *args):
    command = ['blender', '-b', '--factory-startup', '--disable-autoexec', '--offline-mode',
               '--python-exit-code', '1', '--python', BASE / 'oracle' / script, '--', *args]
    p = subprocess.run(command, timeout=90, text=True, capture_output=True)
    check(p.returncode == 0, p.stdout + p.stderr)


def check_blend(exe, root):
    blender('blend.py', root / 'fixture.blend')
    row, = run(exe, root, 'native', [dict(op='import', id='x', file='fixture.blend', name='Cube')],
               [dict(id='x', frame=1, outputs=['mesh', 'world_bounds', 'counts', 'volume'])], source=root)
    close(row['world_bounds'], [[4, -4, 0], [6, 0, 6]], 'blend applied dimensions')
    close(row['volume'], 48, 'blend volume')
    check(row['counts'] == dict(vertices=8, edges=12, faces=6), 'blend topology')
    check(len(row['mesh']['uvs']) == 24, 'blend UVs')
    run(exe, root, 'wrong-name', [dict(op='import', id='x', file='fixture.blend', name='FixtureObject')],
        [], source=root, reject=True)
    print('native .blend mesh import: ok')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('exe', type=Path)
    parser.add_argument('--live', action='store_true')
    args = parser.parse_args()
    exe = args.exe.resolve()
    folder = ROOT / 'zig-out' / 'scene3d'
    folder.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(dir=folder, prefix='profiles-'))
    try:
        for case in sorted((BASE / 'profiles').glob('*.json')):
            data = load(case)
            name = case.stem
            out = root / name
            actual = candidate(exe, case, out)
            rows = actual['results']
            for request, row in zip(data['inspect'], rows, strict=True):
                check(set(row) == set(request['outputs']) | {'id', 'frame'}, f'{case}: outputs')
                check(row['id'] == request['id'] and row['frame'] == request.get('frame', 1), 'wrong frame')
            verify_profile(name, rows)
            frames = {r['file']: png(out / r['file']) for r in data.get('renders', [])}
            if name == 'sequence':
                middle = png(out / 'middle.png')
                for a, b, c in zip(frames['ring.png'], frames['orb.png'], middle, strict=True):
                    check((a + b + 1) // 2 == c, 'crossfade mismatch')
            if name in ('shader', 'pathtrace'):
                candidate(exe, case, root / (name + '-replay'))
                for file, pixels in frames.items():
                    check(png(root / (name + '-replay') / file) == pixels, 'nondeterministic render')
            for req in data.get('exports', []):
                check((out / req['file']).stat().st_size > 0, f'{name}: empty export')
            if name in ('triangulate', 'ngon', 'edit_layers', 'edit_select', 'edit_region', 'edit_rinset', 'edit_bevel', 'constraints', 'linked', 'mesh_edits', 'surfaces'):
                check_frozen(case, actual, out, args.live)
                extra = ' and live' if name in ('triangulate', 'ngon', 'edit_layers', 'edit_select', 'edit_region', 'edit_rinset', 'edit_bevel', 'surfaces') and args.live else ''
                print(f'{name}: frozen{extra} differential ok')
            elif args.live and name in ('animation', 'armature', 'geometry_nodes', 'radial', 'lattice', 'shrinkwrap'):
                ref = out / 'blender.json'
                blender(name + '.py', case, ref)
                diff = compare_case(name, load(ref), actual)
                check(not diff, f'{name}: {diff}')
                print(name + ': Blender differential ok')
            else:
                print(name + ': local profile ok')
        error_check(exe, root, [dict(op='cube', id='x'), dict(op='constraint', id='x', kind='copy_location', target='x')],
                    {'error': 'ConstraintCycle', 'operation': None})
        error_check(exe, root, [dict(op='plane', id='x'), dict(op='shrinkwrap', id='x', target='x')],
                    {'error': 'GeometryCycle', 'operation': 1})
        if args.live:
            check_blend(exe, root)
    except Exception:
        print(f'Inspect {root}')
        raise
    shutil.rmtree(root)


if __name__ == '__main__':
    main()
