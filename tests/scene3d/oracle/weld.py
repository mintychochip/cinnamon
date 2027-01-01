"""Compare Blender's evaluated array/weld to imported scene3d snapshots."""
import json
from pathlib import Path
import sys

import bpy


def triangles(objects):
    result = []
    for obj in objects:
        if obj.type != 'MESH':
            continue
        mesh = obj.data
        mesh.calc_loop_triangles()
        uv = mesh.uv_layers.active.data
        for tri in mesh.loop_triangles:
            corners = [list(obj.matrix_world @ mesh.vertices[v].co) + list(uv[i].uv)
                       for v, i in zip(tri.vertices, tri.loops, strict=True)]
            # Canonicalize starting corner only, preserving winding and UV attachment.
            k = corners.index(min(corners))
            result.append(corners[k:] + corners[:k])
    return sorted(result)


case, dest, *files = map(Path, sys.argv[sys.argv.index('--') + 1:])
tile, _, array, weld, placement = json.loads(case.read_text())['operations']
bpy.ops.wm.read_factory_settings(use_empty=True)
mesh = bpy.data.meshes.new('tile')
mesh.from_pydata(tile['vertices'], [], tile['faces'])
for loop, uv in zip(mesh.uv_layers.new().data, tile['uvs'], strict=True):
    loop.uv = uv
obj = bpy.data.objects.new('tile', mesh)
source = bpy.data.objects.new('source', mesh)
source.location = placement['location']
for item in (obj, source):
    bpy.context.collection.objects.link(item)
mod = obj.modifiers.new('copies', 'ARRAY')
mod.use_relative_offset = False
mod.use_constant_offset = True
mod.constant_offset_displace = array['offset']
mod.count = array['count']
obj.modifiers.new('join', 'WELD').merge_threshold = weld['distance']
graph = bpy.context.evaluated_depsgraph_get()
evaluated = obj.evaluated_get(graph)
data = evaluated.data
report = dict(counts=dict(vertices=len(data.vertices), edges=len(data.edges), faces=len(data.polygons)),
              expected=triangles([evaluated, source.evaluated_get(graph)]))
for path in files:
    bpy.ops.wm.read_factory_settings(use_empty=True)
    if path.suffix == '.obj':
        bpy.ops.wm.obj_import(filepath=str(path), forward_axis='Y', up_axis='Z')
    else:
        bpy.ops.import_scene.gltf(filepath=str(path))
    bpy.context.view_layer.update()
    report[path.name] = triangles(bpy.context.scene.objects)
dest.write_text(json.dumps(report, allow_nan=False))
