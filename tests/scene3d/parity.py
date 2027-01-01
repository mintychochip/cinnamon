"""Index actual live probe scopes against public Blender metadata, not pass percentages."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

from suite import BASE, ROOT, digest, load

# A mapping just locates a narrow behavior comparison. Even an exact match on a
# fixture never promotes the corresponding operator or node to full support.
PROBES = {
    'cases/apply.json': ['object.transform_apply', 'object.parent_set', 'object.location_clear',
                         'object.rotation_clear', 'object.scale_clear'],
    'cases/join.json': ['object.join'],
    'cases/objects.json': ['object.origin_set', 'object.delete', 'mesh.separate', 'object.make_single_user'],
    'cases/convert.json': ['object.convert'],
    'cases/parent_clear.json': ['object.parent_clear', 'object.parent_set'],
    'cases/primitives.json': ['mesh.primitive_' + shape + '_add' for shape in
                              ('plane', 'grid', 'uv_sphere', 'cylinder', 'cone', 'torus')],
    'cases/asymmetric.json': ['mesh.primitive_cube_add'],
    'profiles/radial.json': ['mesh.primitive_circle_add', 'mesh.primitive_ico_sphere_add'],
    'cases/edits.json': ['mesh.' + op for op in ('extrude_region', 'inset', 'bevel', 'subdivide', 'delete', 'merge')],
    'cases/modifiers.json': ['ArrayModifier', 'MirrorModifier', 'SolidifyModifier', 'SubsurfModifier'],
    'cases/difference.json': ['BooleanModifier'],
    'profiles/mesh_edits.json': ['mesh.' + op for op in ('quads_convert_to_tris', 'flip_normals', 'poke',
                                'split', 'duplicate', 'normals_make_consistent', 'remove_doubles',
                                'dissolve_edges', 'fill_holes', 'vert_connect', 'dissolve_verts', 'dissolve_faces', 'beautify_fill', 'dissolve_limited', 'vertices_smooth', 'edge_rotate', 'edge_split', 'bridge_edge_loops', 'edge_face_add')],
    'profiles/edit_layers.json': ['mesh.' + op for op in ('extrude_region', 'inset', 'subdivide', 'delete', 'merge')],
    'profiles/edit_select.json': ['mesh.extrude_faces_indiv', 'mesh.inset', 'mesh.extrude_region', 'mesh.select_all'],
    'profiles/edit_region.json': ['mesh.extrude_region', 'mesh.extrude_region_shrink_fatten', 'mesh.select_all'],
    'profiles/edit_rinset.json': ['mesh.inset', 'mesh.select_all'],
    'profiles/edit_bevel.json': ['mesh.bevel'],
    'profiles/triangulate.json': ['TriangulateModifier'],
    'profiles/ngon.json': ['TriangulateModifier'],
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
    'parent_clear': ('direct-parented cubes: clear then parent moved, keep under uniform, reflected and sheared parents, quaternion child, inverse then parent moved, orphan',
                'world matrix and bounds of each child, local mesh',
                'non-identity parent-inverse states (no inverse slot in this model), animated or rigid-body keep, singular world bases, gimbal-locked decomposition'),
    'convert': ('array, subdivision and placed stacks baked into base geometry',
                'ordered local mesh, world matrix and bounds',
                'non-mesh sources, shape-key and rigid-body conversion'),
    'objects': ('origin modes on flat and closed meshes, loose separate, delete with child',
                'local topology, world matrix and bounds per resulting object',
                'volume center of zero-volume meshes, animated or referenced removals'),
    'join': ('cubes with a discarded array modifier, layered quads, transformed target',
             'joined local topology, attribute union with zero fill, world bounds and matrix',
             'materials and shape keys, referenced or animated joined objects'),
    'apply': ('single cubes and parented children, TRS basis; transform clears per component incl. quaternion child', 'local mesh after baking or clearing components, world matrix and bounds',
              'matrix-basis objects, animated or constrained transforms, multi-user data, delta transforms'),
    'primitives': ('object creation', 'oriented topology, measures', 'UV generation, edit mode'),
    'asymmetric': ('object creation', 'indexed cube, world transform', 'UV generation, edit mode'),
    'radial': ('object creation', 'oriented topology', 'UV generation, edit mode'),
    'edits': ('local BMesh, explicit components', 'oriented topology', 'operator selection and active elements'),
    'modifiers': ('local mesh stack', 'oriented topology', 'merge, limit surface, UVs'),
    'difference': ('two translated cubes', 'volume only', 'face splitting, degeneracy and other operations'),
    'mesh_edits': ('single active mesh in edit mode', 'oriented incidence under vertex bijection', 'selection state, layers, unequal bridge loops, bridge cuts/profile and multi-loop chains, verts-only face creation, branching face-add selections'),
    'edit_layers': ('single planar meshes with UV and point/face/corner scalar layers',
                    'oriented loops with UVs and attribute values under vertex bijection',
                    'multi-face selection, non-planar extrude layers'),
    'edit_select': ('adjacent cube faces and disjoint quads, explicit face lists with layers',
                    'oriented loops with UVs and attributes; wall data follows earliest face around edge',
                    'region (non-individual) extrude/inset, operator shrink-fatten extrapolation, bevel layers'),
    'edit_region': ('adjacent cube faces, coplanar slab and single face, explicit face lists with layers',
                    'shared caps at offset-plane crossings; oriented loops with UVs and attributes',
                    'region inset, vertices in over three selected planes, operator attribute extrapolation'),
    'edit_rinset': ('adjacent cube faces, coplanar slab and single face, even offset with layers',
                    'shared inner vertices on internal edges; oriented loops with UVs and attributes',
                    'uneven (bisector) region inset, vertices where selected faces disagree on the inner point'),
    'edit_bevel': ('closed convex cube and brick, one segment, with UV and point/face/corner scalar layers',
                   'mean-value interpolation in each output face source; oriented loops under vertex bijection',
                   'multiple segments, non-convex or open meshes, vertex-only bevel'),
    'triangulate': ('linked mesh, loose edge', 'indexed faces, UV loops and undirected edges', 'beauty quads, ties'),
    'ngon': ('linked planar pentagon, dart, L hexagon and quad, loose edge',
             'oriented triangle loops with corner UVs and undirected edges, clip and beauty',
             'non-planar or holed n-gons, faces over 4096 corners, beauty ties'),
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
    'silhouette': ('CPU Cycles camera', 'foreground masks', 'color, depth, normals and lighting'),
    'visibility': ('two transformed cubes, pixel centers', 'mask, object index, albedo, depth, normal',
                   'not Cycles shading, antialiasing or color management'),
    'blend_roundtrip': ('plain and compressed input templates',
                        'mesh patch, UVs, duplicate, shader link, animated bounds on reopen',
                        'new projects, native graph evaluation, external libraries and bakes'),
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
    record: dict[str, object] = dict(
        context=context, comparison=comparison, gaps=gaps, case_sha256=digest(file),
        comparator=runner + '.py', replay=command, result='passed' if passed else 'not run',
    )
    if file.suffix == '.json':
        job = load(file)
        record.update(samples=job['operations'], inspections=job['inspect'])
    elif name in ('visibility', 'silhouette'):
        if name == 'visibility':
            from visibility import OPS, RENDERS, LIMITS
            record['max_byte_error_allowed'] = LIMITS
        else:
            from silhouette import OPERATIONS as OPS, RENDERS
        record.update(samples=OPS, renders=RENDERS)
    elif name == 'deform':
        from deform import CASES
        record['samples'] = CASES
    elif name == 'workflow':
        record['samples'] = [dict(op='array', count=2, offset=[1, 0, 0]), dict(op='weld', distance=.001)]
    return record


# Separate passing native invariants from differential evidence. Keep every
# workflow in a named workstream; don't silently lose new profiles from reports.
DOMAINS = {
    'scene': 'empty identity negative asymmetric nested rotations corners collection linked apply join objects convert parent_clear',
    'modeling': 'primitives edits modifiers difference radial mesh_edits edit_layers edit_select edit_region edit_rinset edit_bevel triangulate ngon surfaces lattice '
                'shrinkwrap topology uv generate deform workflow',
    'time_and_rigging': 'animation constraints armature nla keyframes',
    'procedural_geometry': 'curve field geometry_nodes nodes',
    'imaging': 'silhouette visibility shader pathtrace compositor',
    'authoring_and_simulation': 'cloth liquid particles rigid_body paint sculpt strokes',
    'production': 'blend_roundtrip sequence ply usda',
}


def workflows(probes, passed):
    by_name = {name: domain for domain, names in DOMAINS.items() for name in names.split()}
    paths = set(probes)
    for folder in ('cases', 'profiles'):
        paths.update(str(file.relative_to(BASE)) for file in (BASE / folder).glob('*.json'))
    report = {domain: {} for domain in DOMAINS}
    for path in sorted(paths):
        name = Path(path).stem
        record = probes.get(path)
        if record:
            kind = 'differential'
        elif path.startswith('cases/'):
            kind = 'differential'
            record = dict(replay='python3 tests/scene3d/suite.py zig-out/bin/scene3d --live',
                          comparison='indexed result fields', gaps='only sampled inputs')
        else:
            kind = 'approximate' if name in ('cloth', 'liquid', 'particles', 'rigid_body') else 'native only'
            record = dict(replay='python3 tests/scene3d/profiles.py zig-out/bin/scene3d',
                          comparison='local profile checks', gaps='no differential for this job')
        report[by_name[name]][path] = dict(kind=kind, result='passed' if passed else 'not run',
                                          case_sha256=digest(BASE / path), replay=record['replay'],
                                          comparison=record['comparison'], gaps=record['gaps'])
    return report


# Out-of-scope taxonomy from the plan's boundaries: the desktop interface,
# window management, bpy syntax and arbitrary Python add-ons are excluded,
# while effects reproducible with explicit context stay in scope. Rules run
# in order and apply only to entries without a probe.
EXCLUSIONS = {
    'window_ui': 'Window/workspace/editor UI; no scene-data effect to reproduce headlessly.',
    'scripting': 'Text-editor or Python execution surface; arbitrary add-ons are out of scope.',
    'view_navigation': 'View, cursor or camera navigation state; batch cases set cameras explicitly.',
    'selection_only': 'Only changes editor selection; batch cases name components explicitly.',
    'session_state': 'Mode, undo or session state; batch evaluation has no modal session.',
    'modal_transform': 'Modal transform tool; batch cases assign transforms directly.',
    'duplicate_macro': 'Editor macro whose effect is covered by the underlying mesh operator.',
    'layout_only': 'Graph layout annotation with no evaluation effect.',
}

_UI_NAMESPACES = {'screen', 'workspace', 'ui', 'uilist', 'buttons', 'info', 'console',
                  'spreadsheet', 'outliner', 'file', 'view2d', 'gizmogroup',
                  'preferences', 'extensions'}


def exclusion_for(name):
    import re
    namespace, _, op = name.partition('.')
    if name.endswith(('NodeReroute', 'NodeFrame')) or op in ('reroute', 'frame'):
        return 'layout_only'
    if namespace in _UI_NAMESPACES:
        return 'window_ui'
    if namespace == 'wm' and not any(token in op for token in
                                     ('import', 'export', 'append', 'link', 'lib_', 'save', 'open_mainfile', 'drop_blend', 'drop_import', 'batch_rename', 'blend_strings')):
        return 'window_ui'
    if namespace in ('text', 'script', 'text_editor'):
        return 'scripting'
    if namespace == 'transform':
        return 'modal_transform'
    if namespace == 'view3d':
        return 'duplicate_macro' if op.startswith('edit_mesh_extrude') else 'view_navigation'
    if 'mode_set' in op or 'mode_toggle' in op or op in ('undo', 'redo', 'undo_history', 'redo_last', 'undo_push', 'undo_redo', 'flush_edits'):
        return 'session_state'
    if re.search(r'(^|_)select(_|$)', op) or op in ('hide', 'reveal', 'hide_view_set', 'hide_view_clear'):
        return 'selection_only'
    if (op.startswith('view_') and not op.startswith('view_layer')) or op.startswith('play_'):
        return 'view_navigation'
    return None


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
        excluded = {}
        for name in names:
            category = None if name in linked else exclusion_for(name)
            item = dict(parameters=inv['parameter_metadata'][name], probes=linked.get(name, []),
                        status='partial probe' if name in linked else
                        'out of scope' if category else 'unprobed')
            if category:
                item['exclusion'] = dict(category=category, rationale=EXCLUSIONS[category])
                excluded.setdefault(category, []).append(name)
            elif name not in linked:
                item['gap'] = 'No context or parameter sample tested; scope needs review.'
            entries[name] = item
        summary[family] = dict(profile_evidence=linked, unmapped=missing, entries=entries,
                               excluded={k: sorted(v) for k, v in sorted(excluded.items())})
        n_excluded = sum(len(v) for v in excluded.values())
        print(f'{family}: {len(linked)} with a partial probe; {len(missing)} unmapped '
              f'({n_excluded} out of scope, {len(missing) - n_excluded} in scope and unprobed)')
    probes = {path: describe(path, args.live_passed) for path in [*PROBES, 'blend_roundtrip.py', 'visibility.py']}
    for name, entry in summary['operators']['entries'].items():
        if name.startswith('mesh.') and entry['status'] == 'partial probe':
            if not all('samples' in probes[path] for path in entry['probes']):
                raise ValueError(f'missing mesh samples: {name}')
    report = dict(version=2, blender=inv['blender'], build=inv['build'], families=summary,
                  candidate_sha256=digest(args.exe) if args.exe else None, probes=probes,
                  domains=workflows(probes, args.live_passed), inventory_types=inv['types'],
                  exclusions=[dict(category=k, rationale=v) for k, v in sorted(EXCLUSIONS.items())],
                  holdouts=dict(seed=0x3D, count=8, scope='single cube transform'),
                  replay='zig build scene3d-parity',
                  scope='RNA limits and static choices are discovery metadata, not supported ranges. '
                        'Samples apply only to their named jobs. No complete operator or UI parity implied.')
    with tempfile.TemporaryDirectory(dir=output) as scratch:
        staged = Path(scratch) / 'parity.json'
        staged.write_text(json.dumps(report, indent=2, allow_nan=False) + '\n')
        staged.replace(output / 'parity.json')


if __name__ == '__main__':
    main()
