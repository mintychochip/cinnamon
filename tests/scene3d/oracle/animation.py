"""Capture world transforms and deformed vertices with the public scene API."""
import json
from pathlib import Path
import sys
import bpy


def set_keys(owner, field, curve, index=-1):
    if not curve.get('keys'):
        setattr(owner, field, curve['value'])
        return
    for k in curve['keys']:
        if index < 0:
            setattr(owner, field, k['value'])
        else:
            getattr(owner, field)[index] = k['value']
        owner.keyframe_insert(data_path=field, index=index, frame=k['frame'])
    anim = owner.id_data.animation_data
    bag = anim.action.layers[0].strips[0].channelbag(anim.action_slot)
    channel = next(c for c in bag.fcurves if c.data_path == owner.path_from_id(field)
                   and (index < 0 or c.array_index == index))
    for point, key in zip(channel.keyframe_points, curve['keys'], strict=True):
        point.interpolation = key.get('interpolation', 'linear').upper()
        for side in ('left', 'right'):
            if side in key:
                setattr(point, f'handle_{side}_type', 'FREE')
                setattr(point, f'handle_{side}', key[side])
    channel.update()


def main(case):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    objects = {}
    for p in case['operations']:
        name = p['id']
        op = p['op']
        obj = objects.get(name)
        if op == 'mesh':
            data = bpy.data.meshes.new(name)
            data.from_pydata(p['vertices'], [], p['faces'])
            obj = objects[name] = bpy.data.objects.new(name, data)
            bpy.context.collection.objects.link(obj)
        elif op == 'cube':
            bpy.ops.mesh.primitive_cube_add()
            objects[name] = bpy.context.object
        elif op == 'transform':
            obj.location = p['location']
            obj.scale = p.get('scale', [1, 1, 1])
        elif op == 'shape_key':
            if not obj.data.shape_keys:
                obj.shape_key_add(name='Basis')
            block = obj.shape_key_add(name=p['name'], from_mix=False)
            if 'relative_to' in p:
                block.relative_key = obj.data.shape_keys.key_blocks[p['relative_to']]
            for v, co in zip(block.data, p['vertices'], strict=True):
                v.co = co
            set_keys(block, 'value', p['strength'])
        elif op == 'fcurve':
            set_keys(obj, p['channel'], p['curve'], p['axis'])
        elif op == 'constraint':
            c = obj.constraints.new(p['kind'].upper())
            if 'target' in p:
                c.target = objects[p['target']]
            c.influence = p.get('influence', 1)
            if 'distance' in p:
                c.distance = p['distance']
            if 'axes' in p:
                c.use_x, c.use_y, c.use_z = p['axes']
            for key in ('min', 'max'):
                if key in p:
                    for axis, value in zip('xyz', p[key]):
                        setattr(c, f'use_{key}_{axis}', True)
                        setattr(c, f'{key}_{axis}', value)
        else:
            raise ValueError(op)
    rows = []
    for r in case['inspect']:
        bpy.context.scene.frame_set(r['frame'])
        obj = objects[r['id']].evaluated_get(bpy.context.evaluated_depsgraph_get())
        row = dict(id=r['id'], frame=r['frame'], world_matrix=[list(v) for v in obj.matrix_world])
        if 'mesh' in r['outputs']:
            row['mesh'] = dict(vertices=[list(v.co) for v in obj.data.vertices],
                               edges=sorted(sorted(e.vertices) for e in obj.data.edges),
                               faces=[list(f.vertices) for f in obj.data.polygons])
        rows.append(row)
    return dict(version=1, results=rows)


source, out = map(Path, sys.argv[sys.argv.index('--') + 1:])
out.write_text(json.dumps(main(json.loads(source.read_text())), indent=2, allow_nan=False) + '\n')
