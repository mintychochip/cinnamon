"""Capture UV and scalar attribute layers after single-object BMesh edits."""
import json
from pathlib import Path
import sys

import bmesh
import bpy
from mathutils import Vector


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

    bm = bmesh.new()
    bm.from_mesh(data)
    bm.faces.ensure_lookup_table()
    bm.verts.ensure_lookup_table()
    op = edit['op']
    if op == 'extrude':
        face = bm.faces[edit['face']]
        delta = face.normal * edit['distance']
        region = bmesh.ops.extrude_face_region(bm, geom=[face])
        verts = [v for v in region['geom'] if isinstance(v, bmesh.types.BMVert)]
        bmesh.ops.translate(bm, verts=verts, vec=delta)
    elif op == 'inset':
        bmesh.ops.inset_individual(bm, faces=[bm.faces[edit['face']]], thickness=edit['distance'],
                                   use_even_offset=edit.get('even', True))
    elif op == 'subdivide':
        bmesh.ops.subdivide_edges(bm, edges=list(bm.edges), cuts=1, use_grid_fill=True)
    elif op == 'delete' and edit.get('faces'):
        bmesh.ops.delete(bm, geom=[bm.faces[i] for i in edit['faces']], context='FACES')
    elif op == 'delete':
        bmesh.ops.delete(bm, geom=[bm.verts[i] for i in edit['vertices']], context='VERTS')
    elif op == 'merge':
        verts = [bm.verts[i] for i in edit['vertices']]
        center = sum((v.co for v in verts), Vector()) / len(verts)
        bmesh.ops.pointmerge(bm, verts=verts, merge_co=center)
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
