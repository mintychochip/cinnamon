"""Blender camera and scene ray queries, not an antialiased Cycles pass."""
import json
import math
from pathlib import Path
import sys

import bpy
from mathutils import Vector


def capture(job, out):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    objects = {}
    for op in job['operations']:
        name = op['id']
        if op['op'] == 'cube':
            bpy.ops.mesh.primitive_cube_add(size=op['size'])
            obj = objects[name] = bpy.context.object
            obj.pass_index = len(objects)
        elif op['op'] == 'transform':
            obj = objects[name]
            obj.location = op['location']
            obj.rotation_euler = op['rotation']
            obj.scale = op['scale']
        elif op['op'] == 'material':
            objects[name].color = [v / 255 for v in op['color']] + [1]
        else:
            raise ValueError(op)
    bpy.ops.object.camera_add()
    camera = scene.camera = bpy.context.object
    for request in job['renders']:
        o = request['options']
        if o['pass'] != 'mask':
            continue
        w, h = o['width'], o['height']
        camera.location = o['eye']
        camera.rotation_euler = (Vector(o['target']) - camera.location).to_track_quat('-Z', 'Y').to_euler()
        camera.data.type = 'PERSP' if o['projection'] == 'perspective' else 'ORTHO'
        camera.data.ortho_scale = o['ortho_scale']
        camera.data.angle = math.radians(o['fov'])
        graph = bpy.context.evaluated_depsgraph_get()
        projection = camera.calc_matrix_camera(graph, x=w, y=h).inverted()
        view = camera.matrix_world.inverted()
        near, far = o['depth_range']
        buffers = {k: bytearray() for k in ('normal', 'depth', 'mask', 'albedo', 'object_index')}
        for y in range(h):
            for x in range(w):
                def unproject(z):
                    p = projection @ Vector(((2*x+1)/w - 1, 1 - (2*y+1)/h, z, 1))
                    return camera.matrix_world @ (p.xyz / p.w)
                start = unproject(-1)
                hit, point, normal, _, obj, _ = scene.ray_cast(graph, start, unproject(0) - start)
                if not hit:
                    for buffer in buffers.values():
                        buffer.extend(bytes(3))
                    continue
                depth = -(view @ point).z
                buffers['mask'].extend([255]*3)
                buffers['depth'].extend([round(255 * min(1, max(0, (depth-near)/(far-near))))]*3)
                buffers['normal'].extend(round(127.5*(1+v)) for v in normal)
                buffers['albedo'].extend(round(v*255) for v in obj.color[:3])
                buffers['object_index'].extend(obj.pass_index.to_bytes(3, 'big'))
        for key, data in buffers.items():
            (out / f"{o['projection']}-{key}.rgb").write_bytes(data)
    (out / 'build.json').write_text(json.dumps(dict(build=bpy.app.build_hash.decode(), blender=bpy.app.version_string)))


case, folder = map(Path, sys.argv[sys.argv.index('--') + 1:])
capture(json.loads(case.read_text()), folder)
