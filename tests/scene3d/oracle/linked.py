"""Blender public API adapter for the linked mesh profile (object mode unless editing)."""
import json
from pathlib import Path
import sys

import bpy
from mathutils import Vector


def activate(obj):
    bpy.ops.object.select_all(action='DESELECT')
    obj.select_set(True)
    bpy.context.view_layer.objects.active = obj


def apply(objects, spec):
    op, name = spec['op'], spec['id']
    if op in ('empty', 'mesh'):
        data = None
        if op == 'mesh':
            data = bpy.data.meshes.new(name)
            data.from_pydata(spec['vertices'], [], spec['faces'])
        obj = bpy.data.objects.new(name, data)
        bpy.context.collection.objects.link(obj)
        objects[name] = obj
        return
    if op == 'duplicate':
        activate(objects[spec['source']])
        bpy.ops.object.duplicate(linked=spec['linked'])
        obj = bpy.context.active_object
        obj.name = name
        objects[name] = obj
        return
    obj = objects[name]
    if op == 'transform':
        for key, prop in [('location', 'location'), ('rotation', 'rotation_euler'), ('scale', 'scale')]:
            if key in spec:
                setattr(obj, prop, spec[key])
    elif op == 'parent':
        activate(objects[spec['parent']])
        obj.select_set(True)
        bpy.ops.object.parent_set(type='OBJECT', keep_transform=False)
        # v1 retains the local TRS, with no compensating inverse.
        obj.matrix_parent_inverse.identity()
    elif op == 'array':
        mod = obj.modifiers.new('row', 'ARRAY')
        mod.use_relative_offset = False
        mod.use_constant_offset = True
        mod.constant_offset_displace = spec['offset']
        mod.count = spec['count']
    elif op == 'mirror':
        mod = obj.modifiers.new('reflection', 'MIRROR')
        mod.use_axis = tuple(axis == spec['axis'] for axis in 'xyz')
        mod.use_mirror_merge = False
    elif op == 'subdivide':
        activate(obj)
        bpy.ops.object.mode_set(mode='EDIT')
        bpy.ops.mesh.select_all(action='SELECT')
        bpy.ops.mesh.subdivide(number_cuts=1, smoothness=0)
        bpy.ops.object.mode_set(mode='OBJECT')
    else:
        raise ValueError(op)


def sample(obj, frame):
    bpy.context.scene.frame_set(frame)
    bpy.context.view_layer.update()
    evaluated = obj.evaluated_get(bpy.context.evaluated_depsgraph_get())
    data, world = evaluated.data, evaluated.matrix_world
    mesh = dict(vertices=[list(v.co) for v in data.vertices], edges=[list(e.vertices) for e in data.edges],
                faces=[list(p.vertices) for p in data.polygons])
    # As in capture.py, world_bounds encloses the transformed local bounding box.
    points = [world @ Vector(corner) for corner in evaluated.bound_box]
    return dict(id=obj.name, frame=frame, mesh=mesh, counts={k: len(v) for k, v in mesh.items()},
                world_matrix=[list(row) for row in world],
                world_bounds=[[fn(p[i] for p in points) for i in range(3)] for fn in (min, max)])


def main(source, out):
    case = json.loads(source.read_text())
    bpy.ops.wm.read_factory_settings(use_empty=True)
    objects = {}
    for spec in case['operations']:
        apply(objects, spec)
    rows = [sample(objects[r['id']], r['frame']) for r in case['inspect']]
    out.write_text(json.dumps(dict(blender=bpy.app.version_string, build=bpy.app.build_hash.decode(),
                                   artifact=dict(version=1, results=rows)), indent=2, allow_nan=False) + '\n')


main(*map(Path, sys.argv[sys.argv.index('--') + 1:]))
