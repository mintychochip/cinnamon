"""Capture layers after region extrude: shared caps at offset-plane crossings."""
import json
from pathlib import Path
import sys

import bmesh
import bpy
from mathutils import Matrix, Vector


def delta(normals, distance):
    unique = []
    for n in normals:
        if not any(abs(old.dot(n)) > 1 - 1e-9 for old in unique):
            unique.append(n)
    k = len(unique)
    if k == 1:
        return unique[0] * distance
    gram = Matrix.Identity(k)
    for i, n in enumerate(unique):
        for j, q in enumerate(unique):
            gram[i][j] = n.dot(q)
    alpha = gram.inverted() @ Vector([distance] * k)
    out = Vector()
    for n, a in zip(unique, alpha):
        out += n * a
    return out


def probe(source, edit, request):
    if source['op'] != 'mesh' or edit['op'] != 'extrude' or not edit.get('region') \
            or not source['id'] == edit['id'] == request['id']:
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

    bm = bmesh.new()
    bm.from_mesh(data)
    bm.faces.ensure_lookup_table()
    bm.verts.ensure_lookup_table()
    selected = [bm.faces[i] for i in edit['faces']]
    chosen = set(edit['faces'])
    standalone = all(len(edge.link_faces) <= len([f for f in edge.link_faces if f.index in chosen])
                     for f in selected for edge in f.edges)
    moves = {}
    for v in {v for f in selected for v in f.verts}:
        normals = [f.normal for f in selected if v in f.verts]
        moves[tuple(v.co)] = delta(normals, edit['distance'])
    region = bmesh.ops.extrude_face_region(bm, geom=selected)
    for item in region['geom']:
        if isinstance(item, bmesh.types.BMVert):
            bmesh.ops.translate(bm, verts=[item], vec=moves[tuple(item.co)])
    if not standalone:
        bmesh.ops.delete(bm, geom=selected, context='FACES_ONLY')
        # The region operator leaves no loose internal edges behind.
        loose = [e for e in bm.edges if not e.link_faces]
        if loose:
            bmesh.ops.delete(bm, geom=loose, context='EDGES')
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
