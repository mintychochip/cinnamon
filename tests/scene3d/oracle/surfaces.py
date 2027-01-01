"""Capture ordered surface generation and a time-dependent stack."""
import json
from pathlib import Path
import sys

import bpy

case, dest = map(Path, sys.argv[sys.argv.index('--') + 1:])
job = json.loads(case.read_bytes())
bpy.ops.wm.read_factory_settings(use_empty=True)
objects = {}
for spec in job['operations']:
    name = spec['id']
    if spec['op'] == 'mesh':
        data = bpy.data.meshes.new(name)
        data.from_pydata(spec['vertices'], spec.get('edges', []), spec['faces'])
        obj = bpy.data.objects.new(name, data)
        bpy.context.collection.objects.link(obj)
        objects[name] = obj
        for layer in spec.get('attributes', []):
            group = obj.vertex_groups.new(name=layer['name'])
            for i, weight in enumerate(layer['values']):
                group.add([i], weight, 'REPLACE')
        continue
    mode = spec['mode']
    if spec['op'] != 'generate' or mode not in ('screw', 'build', 'mask', 'edge_split'):
        raise ValueError(spec)
    mod = objects[name].modifiers.new(mode, mode.upper())
    if mode == 'screw':
        mod.steps = spec['steps']
        mod.screw_offset = spec.get('screw_offset', 0)
    elif mode == 'build':
        mod.frame_start = spec['frame_start']
        mod.frame_duration = spec['frame_duration']
    elif mode == 'mask':
        mod.vertex_group = spec['vertex_group']
        mod.threshold = spec['threshold']
    else:
        mod.use_edge_sharp = False
        mod.split_angle = spec['angle']
results = []
for req in job['inspect']:
    frame = req.get('frame', 1)
    bpy.context.scene.frame_set(frame)
    data = objects[req['id']].evaluated_get(bpy.context.evaluated_depsgraph_get()).data
    mesh = dict(vertices=[list(v.co) for v in data.vertices], edges=[list(e.vertices) for e in data.edges],
                faces=[list(p.vertices) for p in data.polygons])
    counts = {k: len(v) for k, v in mesh.items()}
    if objects[req['id']].vertex_groups:
        group, = objects[req['id']].vertex_groups
        mesh['attributes'] = [dict(name=group.name, domain='point',
                                   values=[next(g.weight for g in v.groups if g.group == group.index)
                                           for v in data.vertices])]
    results.append(dict(id=req['id'], frame=frame, mesh=mesh, counts=counts))
dest.write_text(json.dumps(dict(build=bpy.app.build_hash.decode(), blender=bpy.app.version_string,
                                artifact=dict(version=1, results=results)), allow_nan=False))
