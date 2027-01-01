"""Index actual live probe scopes against public Blender metadata, not pass percentages."""
import json
from pathlib import Path
import subprocess
import tempfile

import argparse

from suite import BASE, ROOT, digest, load

# A mapping just locates a narrow behavior comparison. Even an exact match on a
# fixture never promotes the corresponding operator or node to full support.
PROBES = {
    'cases/primitives.json': ['mesh.primitive_' + shape + '_add' for shape in
                              ('plane', 'grid', 'uv_sphere', 'cylinder', 'cone', 'torus')],
    'cases/asymmetric.json': ['mesh.primitive_cube_add'],
    'profiles/radial.json': ['mesh.primitive_circle_add', 'mesh.primitive_ico_sphere_add'],
    'cases/edits.json': ['mesh.' + op for op in ('extrude_region', 'inset', 'bevel', 'subdivide', 'delete', 'merge')],
    'cases/modifiers.json': ['ArrayModifier', 'MirrorModifier', 'SolidifyModifier', 'SubsurfModifier'],
    'cases/difference.json': ['BooleanModifier'],
    'profiles/mesh_edits.json': ['mesh.' + op for op in ('quads_convert_to_tris', 'flip_normals', 'poke',
                                'split', 'duplicate', 'normals_make_consistent', 'remove_doubles',
                                'dissolve_edges', 'fill_holes')],
    'profiles/triangulate.json': ['TriangulateModifier'],
    'profiles/surfaces.json': ['ScrewModifier', 'BuildModifier', 'MaskModifier', 'EdgeSplitModifier'],
    'profiles/linked.json': ['object.duplicate', 'object.parent_set', 'mesh.subdivide', 'ArrayModifier', 'MirrorModifier'],
    'profiles/constraints.json': ['CopyRotationConstraint', 'CopyTransformsConstraint', 'ChildOfConstraint',
                                  'CopyLocationConstraint', 'CopyScaleConstraint', 'LimitLocationConstraint',
                                  'LimitScaleConstraint', 'LimitDistanceConstraint'],
    'profiles/animation.json': ['CopyLocationConstraint', 'LimitLocationConstraint', 'CopyScaleConstraint',
                                'LimitScaleConstraint', 'LimitDistanceConstraint', 'TrackToConstraint'],
    'profiles/armature.json': ['ArmatureModifier'],
    'profiles/geometry_nodes.json': ['NodesModifier', 'GeometryNodeInputPosition', 'GeometryNodeInputSceneTime',
                                     'GeometryNodeSetPosition', 'GeometryNodeStoreNamedAttribute',
                                     'GeometryNodeInputNamedAttribute', 'ShaderNodeValue', 'ShaderNodeSeparateXYZ',
                                     'ShaderNodeCombineXYZ', 'ShaderNodeMath', 'NodeGroupInput', 'NodeGroupOutput',
                                     'NodeSocketGeometry'],
    'profiles/shrinkwrap.json': ['ShrinkwrapModifier'],
    'profiles/lattice.json': ['LatticeModifier'],
    'ply.py': ['wm.ply_export', 'wm.ply_import'],
    'usda.py': ['wm.usd_export', 'wm.usd_import'],
    'deform.py': ['SimpleDeformModifier', 'SmoothModifier', 'DisplaceModifier', 'CastModifier', 'WaveModifier'],
    'workflow.py': ['WeldModifier', 'wm.obj_export', 'wm.obj_import', 'wm.stl_export', 'wm.stl_import',
                    'import_scene.gltf', 'export_scene.gltf'],
    'silhouette.py': ['render.render'],
}


# Describe what was actually compared, not the entire API suggested by an ID.
# Parameters in job files are discrete samples, never continuous intervals.
SCOPES = {
    'primitives': ('object creation', 'oriented topology, measures', 'UV generation, edit mode'),
    'asymmetric': ('object creation', 'indexed cube, world transform', 'UV generation, edit mode'),
    'radial': ('object creation', 'oriented topology', 'UV generation, edit mode'),
    'edits': ('local BMesh, explicit components', 'oriented topology', 'operator selection and active elements'),
    'modifiers': ('local mesh stack', 'oriented topology', 'merge, limit surface, UVs'),
    'difference': ('two translated cubes', 'volume only', 'face splitting, degeneracy and other operations'),
    'mesh_edits': ('single active mesh in edit mode', 'oriented incidence under vertex bijection', 'selection state, layers'),
    'triangulate': ('linked mesh, loose edge', 'indexed faces, UV loops and undirected edges', 'beauty, n-gons, ties'),
    'surfaces': ('local stack, nonsequential frame seeks', 'oriented incidence and mask weights',
                 'random build order, multi-edge sweeps, smooth masks, sharp tags'),
    'linked': ('static hierarchy and local duplicates', 'oriented topology, bounds and matrices', 'external links, persistence'),
    'constraints': ('static world space', 'world matrices', 'bones, alternate spaces, animation'),
    'animation': ('keyed objects', 'sampled matrices and geometry', 'drivers, alternate spaces'),
    'armature': ('two bones', 'deformed points', 'pose matrices, envelopes'),
    'geometry_nodes': ('single geometry group', 'final geometry and bounds', 'intermediate sockets and nested groups'),
    'shrinkwrap': ('moving target', 'evaluated mesh', 'multiple targets, culling'),
    'lattice': ('weighted cage', 'evaluated mesh', 'other resolutions and interpolation modes'),
    'deform': ('weighted vertices, frame 3', 'indexed positions', 'different masks and frame sequences'),
    'workflow': ('array/weld, mesh exchange', 'counts, geometry and UV seams', 'connected weld, materials and animation'),
    'ply': ('static exchange', 'mesh interchange', 'arbitrary properties'),
    'usda': ('static exchange', 'mesh interchange', 'composition and animation'),
    'silhouette': ('CPU camera', 'foreground masks', 'color, depth, normals and lighting'),
    'blend_roundtrip': ('existing template', 'mesh patch and reopen', 'new projects, linked data, graphs and bakes'),
}


def describe(path, passed):
    file = BASE / path
    name = file.stem
    context, comparison, gaps = SCOPES[name]
    runner = name if file.suffix == '.py' or name in ('constraints', 'linked', 'mesh_edits') else (
        'suite' if file.parent.name == 'cases' else 'profiles')
    command = f'python3 tests/scene3d/{runner}.py zig-out/bin/scene3d'
    if runner in ('suite', 'profiles', 'workflow'):
        command += ' --live'
    record: dict[str, object] = dict(context=context, comparison=comparison, gaps=gaps, case_sha256=digest(file),
                  comparator=runner + '.py', replay=command, result='passed' if passed else 'not run')
    if file.suffix == '.json':
        job = load(file)
        record.update(samples=job['operations'], inspections=job['inspect'])
    elif name == 'deform':
        from deform import CASES
        record['samples'] = CASES
    elif name == 'workflow':
        record['samples'] = [dict(op='array', count=2, offset=[1, 0, 0]), dict(op='weld', distance=.001)]
    return record


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('exe', type=Path, nargs='?')
    parser.add_argument('--live-passed', action='store_true', help='build step only, after all live dependencies pass')
    args = parser.parse_args()
    if args.live_passed and not args.exe:
        parser.error('missing tested executable')
    output = ROOT / 'zig-out' / 'scene3d'
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as scratch:
        dest = Path(scratch) / 'inventory.json'
        subprocess.run(['blender', '-b', '--factory-startup', '--disable-autoexec', '--offline-mode',
                        '--python-exit-code', '1', '--python', BASE / 'oracle/inventory.py', '--', dest],
                       check=True, timeout=90)
        inv = load(dest)
    pinned = load(BASE / 'frozen/identity.json')['manifest']
    if (inv['build'], inv['blender']) != (pinned['build'], pinned['blender']):
        raise ValueError('inventory and fixtures use different reference builds')
    families = {'operators': sorted(inv['operators']), **inv['families']}
    evidence = {}
    for path, names in PROBES.items():
        if not (BASE / path).is_file():
            raise ValueError(f'missing evidence: {path}')
        for name in names:
            if not any(name in family for family in families.values()):
                raise ValueError(f'unknown reference feature: {name}')
            evidence.setdefault(name, []).append(path)
    summary = {}
    for family, names in families.items():
        linked = {name: evidence[name] for name in names if name in evidence}
        missing = sorted(set(names) - set(linked))
        entries = {}
        for name in names:
            item = dict(parameters=inv['parameter_metadata'][name], probes=linked.get(name, []),
                        status='partial probe' if name in linked else 'unprobed')
            if name not in linked:
                item['gap'] = 'No context or parameter sample tested; scope needs review.'
            entries[name] = item
        summary[family] = dict(profile_evidence=linked, unmapped=missing, entries=entries)
        print(f'{family}: {len(linked)} with a partial probe; {len(missing)} unmapped')
    probes = {path: describe(path, args.live_passed) for path in [*PROBES, 'blend_roundtrip.py']}
    report = dict(version=2, blender=inv['blender'], build=inv['build'], families=summary,
                  candidate_sha256=digest(args.exe) if args.exe else None, probes=probes,
                  inventory_types=inv['types'], exclusions=[], replay='zig build scene3d-parity',
                  scope='RNA limits and static choices are discovery metadata, not supported ranges. '
                        'Samples apply only to their named jobs. No complete operator or UI parity implied.')
    (output / 'parity.json').write_text(json.dumps(report, indent=2) + '\n')


if __name__ == '__main__':
    main()
