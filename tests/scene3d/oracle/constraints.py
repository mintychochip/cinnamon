"""World-space object constraints via Blender's public dependency graph."""
import json
from pathlib import Path
import sys

import bpy
from mathutils import Matrix


KINDS = {'copy_rotation', 'copy_transforms', 'child_of', 'copy_location', 'copy_scale',
         'limit_location', 'limit_scale', 'limit_distance'}


def constrain(obj, objects, op):
    kind = op['kind']
    if kind not in KINDS:
        raise ValueError(kind)
    c = obj.constraints.new(kind.upper())
    c.owner_space = 'WORLD'
    if 'target' in op:
        c.target = objects[op['target']]
        c.target_space = 'WORLD'
    c.influence = op.get('influence', 1)
    if kind == 'child_of':
        # Use the authored bind transform, not Blender's automatic Set Inverse.
        c.set_inverse_pending = False
        c.inverse_matrix = Matrix(op['inverse']) if 'inverse' in op else Matrix.Identity(4)
    if kind == 'limit_distance':
        c.limit_mode = 'LIMITDIST_INSIDE'
        c.distance = op['distance']
    if 'axes' in op:
        c.use_x, c.use_y, c.use_z = op['axes']
    for bound in ('min', 'max'):
        if bound in op:
            for axis, value in zip('xyz', op[bound], strict=True):
                setattr(c, f'use_{bound}_{axis}', True)
                setattr(c, f'{bound}_{axis}', value)


def capture(case):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    objects = {}
    for op in case['operations']:
        name = op['id']
        if op['op'] == 'cube':
            bpy.ops.mesh.primitive_cube_add()
            objects[name] = bpy.context.object
        elif op['op'] == 'transform':
            obj = objects[name]
            obj.location = op['location']
            obj.rotation_euler = op.get('rotation', (0, 0, 0))
            obj.scale = op.get('scale', (1, 1, 1))
        elif op['op'] == 'constraint':
            constrain(objects[name], objects, op)
        else:
            raise ValueError(op['op'])
    rows = []
    for req in case['inspect']:
        bpy.context.scene.frame_set(req['frame'])
        bpy.context.view_layer.update()
        obj = objects[req['id']].evaluated_get(bpy.context.evaluated_depsgraph_get())
        rows.append(dict(id=req['id'], frame=req['frame'], world_matrix=[list(r) for r in obj.matrix_world]))
    return dict(version=1, results=rows)


source, dest = map(Path, sys.argv[sys.argv.index('--') + 1:])
result = dict(blender=bpy.app.version_string, build=bpy.app.build_hash.decode(),
              artifact=capture(json.loads(source.read_text())))
dest.write_text(json.dumps(result, allow_nan=False, indent=2) + '\n')
