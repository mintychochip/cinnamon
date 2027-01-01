"""Single active object, local coordinates, edit mode, explicit component selection."""
import json
from pathlib import Path
import sys

import bmesh
import bpy


def probe(source, edit, request):
    if (source['op'], edit['op']) != ('mesh', 'topology') or not source['id'] == edit['id'] == request['id']:
        raise ValueError(edit)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.context.scene.frame_set(request['frame'])
    data = bpy.data.meshes.new(source['id'])
    data.from_pydata(source['vertices'], source.get('edges', []), source['faces'])
    obj = bpy.data.objects.new(source['id'], data)
    bpy.context.collection.objects.link(obj)
    bpy.context.view_layer.objects.active = obj
    obj.select_set(True)

    mode = edit['mode']
    domain = {'weld': 'VERT', 'vert_connect': 'VERT', 'dissolve_verts': 'VERT',
              'smooth': 'VERT',
              'dissolve': 'EDGE', 'fill_holes': 'EDGE', 'edge_rotate': 'EDGE', 'edge_split': 'EDGE',
              'bridge_loops': 'EDGE', 'edge_face_add': 'EDGE'}.get(mode, 'FACE')
    bpy.ops.object.mode_set(mode='EDIT')
    mesh = bpy.ops.mesh
    mesh.select_mode(type=domain)
    if edit.get('faces') or edit.get('edges') or edit.get('vertices'):
        mesh.select_all(action='DESELECT')
        bm = bmesh.from_edit_mesh(data)
        bm.verts.ensure_lookup_table()
        if domain == 'VERT' and edit.get('vertices') is not None and mode != 'weld':
            for vert in bm.verts:
                if vert.index in edit['vertices']:
                    vert.select_set(True)
        elif domain == 'FACE':
            for face in bm.faces:
                if face.index in edit['faces']:
                    face.select_set(True)
        elif mode == 'bridge_loops':
            # The two listed edges seed loops; expand each to its boundary or
            # wire loop (at most two loop-class edges per vertex, as authored).
            klass = [edge for edge in bm.edges if len(edge.link_faces) <= 1]
            by_vert = {}
            for edge in klass:
                for vert in edge.verts:
                    by_vert.setdefault(vert.index, []).append(edge)
            for pair in edit['edges']:
                seed = next(edge for edge in klass if sorted(v.index for v in edge.verts) == sorted(pair))
                found = {seed}
                for start in seed.verts:
                    prev, cur = seed, start
                    while True:
                        others = [edge for edge in by_vert[cur.index] if edge is not prev]
                        if len(others) != 1 or others[0] in found:
                            break
                        prev = others[0]
                        found.add(prev)
                        cur = prev.other_vert(cur)
                for edge in found:
                    edge.select_set(True)
        else:
            for edge in bm.edges:
                if sorted(v.index for v in edge.verts) in edit['edges']:
                    edge.select_set(True)
        bmesh.update_edit_mesh(data, destructive=False)
    else:
        mesh.select_all(action='SELECT')

    operator, params = {
        'triangulate': (mesh.quads_convert_to_tris, dict(quad_method='FIXED')),
        'flip_normals': (mesh.flip_normals, {}),
        'poke': (mesh.poke, dict(center_mode='MEDIAN', offset=0)),
        'split': (mesh.split, {}),
        'duplicate': (mesh.duplicate, {}),
        'recalc_normals': (mesh.normals_make_consistent, dict(inside=False)),
        'weld': (mesh.remove_doubles, dict(threshold=edit.get('distance'), use_centroid=False)),
        'dissolve': (mesh.dissolve_edges, dict(use_verts=False)),
        'fill_holes': (mesh.fill_holes, dict(sides=0)),
        'vert_connect': (mesh.vert_connect, {}),
        'dissolve_verts': (mesh.dissolve_verts, {}),
        'dissolve_faces': (mesh.dissolve_faces, {}),
        'beautify': (mesh.beautify_fill, {}),
        'dissolve_limited': (mesh.dissolve_limited, dict(angle_limit=edit.get('distance', 0))),
        'edge_rotate': (mesh.edge_rotate, dict(use_ccw=edit.get('use_ccw', False))),
        'edge_split': (mesh.edge_split, {}),
        'bridge_loops': (mesh.bridge_edge_loops, dict(twist_offset=edit.get('twist_offset', 0))),
        'edge_face_add': (mesh.edge_face_add, {}),
        'smooth': (mesh.vertices_smooth, dict(factor=edit.get('factor', 0), repeat=edit.get('repeat', 1),
                                              xaxis=edit.get('axes', [True] * 3)[0],
                                              yaxis=edit.get('axes', [True] * 3)[1],
                                              zaxis=edit.get('axes', [True] * 3)[2])),

    }[mode]
    if operator(**params) != {'FINISHED'}:
        raise RuntimeError(edit)
    bpy.ops.object.mode_set(mode='OBJECT')
    geometry = dict(vertices=[list(v.co) for v in data.vertices], edges=[list(e.vertices) for e in data.edges],
                    faces=[list(f.vertices) for f in data.polygons])
    return dict(id=obj.name, frame=bpy.context.scene.frame_current, mesh=geometry,
                counts={key: len(rows) for key, rows in geometry.items()})


case, dest = map(Path, sys.argv[sys.argv.index('--') + 1:])
job = json.loads(case.read_text())
ops = iter(job['operations'])
results = [probe(*args) for args in zip(ops, ops, job['inspect'], strict=True)]
dest.write_text(json.dumps(dict(blender=bpy.app.version_string, build=bpy.app.build_hash.decode(),
                               artifact=dict(version=1, results=results)), allow_nan=False))
