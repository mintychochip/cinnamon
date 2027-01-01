"""Evaluate the lattice profile with Blender's public Lattice modifier."""
import json
from pathlib import Path
import sys

import bpy


def main(case):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    mesh, spec = case['operations']
    data = bpy.data.meshes.new(mesh['id'])
    data.from_pydata(mesh['vertices'], mesh.get('edges', []), mesh['faces'])
    obj = bpy.data.objects.new(mesh['id'], data)
    bpy.context.collection.objects.link(obj)

    grid = bpy.data.lattices.new('Cage')
    grid.points_u, grid.points_v, grid.points_w = spec['resolution']
    mode = {'linear': 'KEY_LINEAR', 'bspline': 'KEY_BSPLINE'}[spec['interpolation']]
    grid.interpolation_type_u = grid.interpolation_type_v = grid.interpolation_type_w = mode
    cage = bpy.data.objects.new('Cage', grid)
    bpy.context.collection.objects.link(cage)
    first, last = grid.points[0].co, grid.points[-1].co
    for i, (lo, hi) in enumerate(zip(spec['min'], spec['max'])):
        cage.scale[i] = (hi - lo) / (last[i] - first[i])
        cage.location[i] = lo - first[i] * cage.scale[i]
    for control in spec['controls']:
        point = grid.points[control['index']]
        point.co_deform = [point.co[i] + d / cage.scale[i] for i, d in enumerate(control['offset'])]

    modifier = obj.modifiers.new('Cage', 'LATTICE')
    modifier.object = cage
    for attr in mesh['attributes']:
        group = obj.vertex_groups.new(name=attr['name'])
        for i, weight in enumerate(attr['values']):
            group.add([i], weight, 'REPLACE')
    modifier.vertex_group = spec['vertex_group']
    modifier.invert_vertex_group = spec.get('invert', False)
    for key in spec['keys']:
        modifier.strength = key['value']
        modifier.keyframe_insert(data_path='strength', frame=key['frame'])
    anim = obj.animation_data
    bag = anim.action.layers[0].strips[0].channelbag(anim.action_slot)
    for curve in bag.fcurves:
        for point in curve.keyframe_points:
            point.interpolation = 'LINEAR'
        curve.update()

    rows = []
    for request in case['inspect']:
        bpy.context.scene.frame_set(request['frame'])
        evaluated = obj.evaluated_get(bpy.context.evaluated_depsgraph_get()).data
        result = dict(vertices=[list(v.co) for v in evaluated.vertices],
                      edges=sorted(sorted(e.vertices) for e in evaluated.edges),
                      faces=[list(f.vertices) for f in evaluated.polygons])
        result["attributes"] = [dict(name=g.name, domain="point", values=[
            next((w.weight for w in v.groups if w.group == g.index), 0.0)
            for v in evaluated.vertices]) for g in obj.vertex_groups]
        rows.append(dict(id=obj.name, frame=request["frame"], mesh=result))
    return dict(version=1, results=rows)


source, out = map(Path, sys.argv[sys.argv.index('--') + 1:])
out.write_text(json.dumps(main(json.loads(source.read_text())), indent=2, allow_nan=False) + '\n')
