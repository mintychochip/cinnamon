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
    data.from_pydata(source['vertices'], [], source['faces'])
    obj = bpy.data.objects.new(source['id'], data)
    bpy.context.collection.objects.link(obj)
    bpy.context.view_layer.objects.active = obj
    obj.select_set(True)

    mode = edit['mode']
    domain = {'weld': 'VERT', 'dissolve': 'EDGE', 'fill_holes': 'EDGE'}.get(mode, 'FACE')
    bpy.ops.object.mode_set(mode='EDIT')
    mesh = bpy.ops.mesh
    mesh.select_mode(type=domain)
    if edit.get('faces') or edit.get('edges'):
        mesh.select_all(action='DESELECT')
        bm = bmesh.from_edit_mesh(data)
        if domain == 'FACE':
            for face in bm.faces:
                if face.index in edit['faces']:
                    face.select_set(True)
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
