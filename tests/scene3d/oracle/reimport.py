"""Run inside Blender: --python reimport.py -- measurements.json FILE..."""
import json
from pathlib import Path
import sys

import bpy


def measure(path):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    # OBJ and STL store the scene's native Z-up coordinates. glTF uses Y-up.
    if path.suffix == '.obj':
        status = bpy.ops.wm.obj_import(filepath=str(path), forward_axis='Y', up_axis='Z')
    elif path.suffix == '.stl':
        status = bpy.ops.wm.stl_import(filepath=str(path), forward_axis='Y', up_axis='Z')
    elif path.suffix in ('.gltf', '.glb'):
        status = bpy.ops.import_scene.gltf(filepath=str(path))
    else:
        raise ValueError(path)
    if 'FINISHED' not in status:
        raise RuntimeError(f'{path}: {status}')
    bpy.context.view_layer.update()
    points = []
    triangles = 0
    for obj in bpy.context.scene.objects:
        if obj.type == 'MESH':
            points.extend(obj.matrix_world @ v.co for v in obj.data.vertices)
            obj.data.calc_loop_triangles()
            triangles += len(obj.data.loop_triangles)
    if not points or not triangles:
        raise ValueError(f'{path}: no mesh triangles')
    bounds = [[reduce_axis(axis) for axis in zip(*points)] for reduce_axis in (min, max)]
    return {'world_bounds': bounds, 'triangles': triangles}


def write_sources(folder):
    """Reverse direction: Blender-authored, transformed geometry with UV seams."""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.mesh.primitive_cube_add(size=2, location=(1, 2, 3))
    bpy.context.object.scale = (1.5, 0.5, 1)
    bpy.context.view_layer.update()
    axes = dict(forward_axis="Y", up_axis="Z")
    bpy.ops.wm.obj_export(filepath=str(folder / "source.obj"), export_materials=False, **axes)
    bpy.ops.wm.stl_export(filepath=str(folder / "source.stl"), **axes)
    bpy.ops.export_scene.gltf(filepath=str(folder / "source.glb"), export_format="GLB", export_materials="NONE")
    bpy.ops.export_scene.gltf(filepath=str(folder / "source.gltf"), export_format="GLTF_SEPARATE",
                              export_materials="NONE")


if __name__ == "__main__":
    out, *files = map(Path, sys.argv[sys.argv.index('--') + 1:])
    out.write_text(json.dumps({p.name: measure(p) for p in files}, allow_nan=False))
    write_sources(out.parent)
