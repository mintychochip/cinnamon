"""Generate an uncompressed mesh-reader fixture using Blender's public API."""
import os
import sys

import bpy

assert bpy.app.version == (5, 0, 1)
output, = sys.argv[sys.argv.index('--') + 1:]
bpy.ops.wm.read_factory_settings(use_empty=True)
bpy.ops.mesh.primitive_cube_add(size=2, location=(5, -2, 3), calc_uvs=True)
obj = bpy.context.object
obj.scale = (1, 2, 3)
bpy.ops.object.transform_apply(location=True, rotation=False, scale=True)
obj.name = 'FixtureObject'
obj.data.name = 'Cube'
bpy.ops.wm.save_as_mainfile(filepath=os.path.abspath(output), compress=False)
print('Mesh:', obj.data.name, 'dimensions:', tuple(obj.dimensions))
