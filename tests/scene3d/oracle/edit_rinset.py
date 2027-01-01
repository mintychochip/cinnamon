"""Capture layers after region inset with boundary weighting enabled."""
import json
from pathlib import Path
import sys

import bmesh
import bpy


def probe(source, edit, request):
    if source['op'] != 'mesh' or edit['op'] != 'inset' or not edit.get('region') \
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
    bmesh.ops.inset_region(bm, faces=[bm.faces[i] for i in edit['faces']],
                           thickness=edit['distance'], use_even_offset=edit.get('even', True),
                           use_boundary=True)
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
