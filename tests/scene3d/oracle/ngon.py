"""Capture evaluated mesh and UV loops for n-gon triangulation probes."""
import json
from pathlib import Path
import sys

import bpy

case, dest = map(Path, sys.argv[sys.argv.index('--') + 1:])
job = json.loads(case.read_bytes())
bpy.ops.wm.read_factory_settings(use_empty=True)
objects = {}
for op in job['operations']:
    name = op['id']
    if op['op'] == 'mesh':
        data = bpy.data.meshes.new(name)
        data.from_pydata(op['vertices'], op['edges'], op['faces'])
        for loop, uv in zip(data.uv_layers.new().data, op['uvs'], strict=True):
            loop.uv = uv
    elif op['op'] == 'duplicate' and op['linked']:
        data = objects[op['source']].data
    elif op['op'] == 'triangulate':
        mod = objects[name].modifiers.new(name, 'TRIANGULATE')
        mod.quad_method = op.get('quad_method', 'fixed').upper()
        mod.ngon_method = op.get('ngon_method', 'beauty').upper()
        mod.min_vertices = op.get('min_vertices', 4)
        continue
    else:
        raise ValueError(op)
    objects[name] = bpy.data.objects.new(name, data)
    bpy.context.collection.objects.link(objects[name])
graph = bpy.context.evaluated_depsgraph_get()
results = []
for req in job['inspect']:
    data = objects[req['id']].evaluated_get(graph).data
    mesh = dict(vertices=[list(v.co) for v in data.vertices], edges=[list(e.vertices) for e in data.edges],
                faces=[list(p.vertices) for p in data.polygons])
    results.append(dict(id=req['id'], frame=1, mesh=mesh, uvs=[list(loop.uv) for loop in data.uv_layers.active.data]))
dest.write_text(json.dumps(dict(build=bpy.app.build_hash.decode(), blender=bpy.app.version_string,
                                artifact=dict(version=1, results=results)), allow_nan=False))
