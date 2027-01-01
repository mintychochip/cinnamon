"""Read public evaluated mesh data after a Shrinkwrap modifier."""
import json
from pathlib import Path
import sys

import bpy


def capture(case):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    objects = {}
    for p in case['operations']:
        name = p['id']
        if p['op'] == 'mesh':
            data = bpy.data.meshes.new(name)
            data.from_pydata(p['vertices'], [], p['faces'])
            objects[name] = bpy.data.objects.new(name, data)
            bpy.context.collection.objects.link(objects[name])
            continue
        obj = objects[name]
        if p['op'] in ('keyframe', 'transform'):
            obj.location = p['location']
            if p['op'] == 'keyframe':
                obj.keyframe_insert(data_path='location', frame=p['frame'])
        elif p['op'] == 'shrinkwrap':
            mod = obj.modifiers.new('wrap', 'SHRINKWRAP')
            mod.target = objects[p['target']]
            mod.wrap_method = p.get('method', 'nearest_surfacepoint').upper()
            mod.offset = p['offset']
            if 'weights' in p:
                group = obj.vertex_groups.new(name='weights')
                for i, weight in enumerate(p['weights']):
                    group.add([i], weight, 'REPLACE')
                mod.vertex_group = group.name
            if mod.wrap_method == 'PROJECT':
                setattr(mod, 'use_project_' + p['axis'], True)
                mod.use_negative_direction = p['negative']
                mod.use_positive_direction = p['positive']
                mod.project_limit = p['limit']
        else:
            raise ValueError(p['op'])
    rows = []
    for request in case['inspect']:
        bpy.context.scene.frame_set(request['frame'])
        obj = objects[request['id']].evaluated_get(bpy.context.evaluated_depsgraph_get())
        mesh = dict(vertices=[list(v.co) for v in obj.data.vertices],
                    edges=sorted(sorted(e.vertices) for e in obj.data.edges),
                    faces=[list(p.vertices) for p in obj.data.polygons])
        rows.append(dict(id=request['id'], frame=request['frame'], mesh=mesh))
    return dict(version=1, results=rows)


src, out = map(Path, sys.argv[sys.argv.index('--') + 1:])
out.write_text(json.dumps(capture(json.loads(src.read_text())), allow_nan=False, indent=2) + '\n')
