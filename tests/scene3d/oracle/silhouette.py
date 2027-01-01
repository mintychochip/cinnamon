"""Blender adapter: render foreground and visible sphere coverage into RGBA PNGs."""
import json
import math
from pathlib import Path
import sys

import bpy
from mathutils import Vector


def capture(case, out):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.render.engine = 'CYCLES'
    scene.cycles.device = 'CPU'
    scene.cycles.samples = 8
    scene.cycles.use_denoising = False
    scene.cycles.max_bounces = 0
    scene.render.film_transparent = True
    scene.render.image_settings.file_format = 'PNG'
    scene.render.image_settings.color_mode = 'RGBA'
    scene.render.image_settings.color_depth = '8'
    scene.render.resolution_percentage = 100

    objects = {}
    for op in case['operations']:
        name = op['id']
        if op['op'] == 'cube':
            bpy.ops.mesh.primitive_cube_add(size=op['size'])
        elif op['op'] == 'sphere':
            bpy.ops.mesh.primitive_uv_sphere_add(radius=op['radius'], segments=op['segments'],
                                                ring_count=op['rings'])
        elif op['op'] == 'transform':
            obj = objects[name]
            obj.location = op['location']
            obj.rotation_euler = op.get('rotation', (0, 0, 0))
            obj.scale = op.get('scale', (1, 1, 1))
            continue
        elif op['op'] == 'material':
            continue  # Colors label objects only in the CLI image.
        else:
            raise ValueError(op)
        objects[name] = bpy.context.object

    bpy.ops.object.camera_add()
    camera = scene.camera = bpy.context.object
    for request in case['renders']:
        options = request['options']
        scene.render.resolution_x = options['width']
        scene.render.resolution_y = options['height']
        camera.location = options['eye']
        direction = Vector(options['target']) - camera.location
        camera.rotation_euler = direction.to_track_quat('-Z', 'Y').to_euler()
        # Square pixels and a square frame make the horizontal and vertical spans equal.
        if options['projection'] == 'orthographic':
            camera.data.type = 'ORTHO'
            camera.data.ortho_scale = options['ortho_scale']
        else:
            camera.data.type = 'PERSP'
            camera.data.angle = math.radians(options['fov'])
        for label in ('all', 'visible'):
            # A holdout punches through alpha but still occludes the sphere.
            objects['a'].is_holdout = label == 'visible'
            scene.render.filepath = str(out / f"{label}-{request['file']}")
            bpy.ops.render.render(write_still=True)


if __name__ == '__main__':
    source, output = map(Path, sys.argv[sys.argv.index('--') + 1:])
    capture(json.loads(source.read_text()), output)
