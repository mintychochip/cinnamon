"""Capture layers after individual multi-face extrude and inset edits."""
import json
from pathlib import Path
import sys

import bmesh
import bpy


def probe(source, edit, request):
    if source['op'] != 'mesh' or not source['id'] == edit['id'] == request['id']:
        raise ValueError(edit)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    data = bpy.data.meshes.new(source['id'])
    data.from_pydata(source['vertices'], [], source['faces'])
    for loop, uv in zip(data.uv_layers.new().data, source['uvs'], strict=True):
        loop.uv = uv
    for attr in source['attributes']:
        layer = data.attributes.new(attr['name'], 'FLOAT', attr['domain'].upper())
        for item, value in zip(layer.data, attr['values'], strict=True):
            item.value = value
    obj = bpy.data.objects.new(source['id'], data)
    bpy.context.collection.objects.link(obj)

    # BMesh translation like capture.py. The extrude-individual operator's
    # shrink/fatten attribute extrapolation is a separate, unmodeled path;
    # its geometry (base face dropped on shells) matches what is built here.
    bm = bmesh.new()
    bm.from_mesh(data)
    bm.faces.ensure_lookup_table()
    faces = [bm.faces[i] for i in edit['faces']]
    if edit['op'] == 'extrude':
        for face in faces:
            delta = face.normal * edit['distance']
            standalone = all(len(edge.link_faces) == 1 for edge in face.edges)
            region = bmesh.ops.extrude_face_region(bm, geom=[face])
            verts = [v for v in region['geom'] if isinstance(v, bmesh.types.BMVert)]
            bmesh.ops.translate(bm, verts=verts, vec=delta)
            if not standalone:
                bmesh.ops.delete(bm, geom=[face], context='FACES_ONLY')
    elif edit['op'] == 'inset':
        bmesh.ops.inset_individual(bm, faces=faces, thickness=edit['distance'],
                                   use_even_offset=edit.get('even', True))
    else:
        raise ValueError(edit)
    bm.to_mesh(data)
    bm.free()
    data.update()

    attributes = [dict(name=attr['name'], domain=attr['domain'],
                       values=[item.value for item in data.attributes[attr['name']].data])
                  for attr in source['attributes']]
    uvs = [list(loop.uv) for loop in data.uv_layers.active.data]
    geometry = dict(vertices=[list(v.co) for v in data.vertices],
                    edges=sorted(sorted(e.vertices) for e in data.edges),
                    faces=[list(p.vertices) for p in data.polygons],
                    uvs=uvs, attributes=attributes)
    counts = {key: len(geometry[key]) for key in ('vertices', 'edges', 'faces')}
    return dict(id=obj.name, frame=1, mesh=geometry, uvs=uvs, attributes=attributes, counts=counts)


case, dest = map(Path, sys.argv[sys.argv.index('--') + 1:])
job = json.loads(case.read_text())
ops = iter(job['operations'])
results = [probe(*args) for args in zip(ops, ops, job['inspect'], strict=True)]
dest.write_text(json.dumps(dict(blender=bpy.app.version_string, build=bpy.app.build_hash.decode(),
                               artifact=dict(version=1, results=results)), allow_nan=False))
