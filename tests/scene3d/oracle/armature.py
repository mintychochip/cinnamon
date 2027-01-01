"""Evaluate the two-bone armature profile with Blender's Armature modifier."""
import json
from pathlib import Path
import sys
import bpy


def main(case):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    mesh, skin = case['operations']
    data = bpy.data.meshes.new(mesh['id'])
    data.from_pydata(mesh['vertices'], [], mesh['faces'])
    obj = bpy.data.objects.new(mesh['id'], data)
    bpy.context.collection.objects.link(obj)

    rig = bpy.data.objects.new('Rig', bpy.data.armatures.new('Rig'))
    bpy.context.collection.objects.link(rig)
    bpy.context.view_layer.objects.active = rig
    bpy.ops.object.mode_set(mode='EDIT')
    bones = rig.data.edit_bones
    for spec in skin['bones']:
        bone = bones.new(spec['name'])
        if 'parent' in spec:
            bone.parent = bones[spec['parent']]
        # A +Y tail gives the profile's identity rest orientation in Blender.
        bone.head = spec.get('rest', {}).get('location', (0, 0, 0))
        bone.tail = bone.head
        bone.tail.y += 1
    bpy.ops.object.mode_set(mode='OBJECT')

    for spec in skin['bones']:
        group = obj.vertex_groups.new(name=spec['name'])
        for weight in spec['weights']:
            group.add([weight['vertex']], weight.get('weight', 1), 'REPLACE')
        pose = rig.pose.bones[spec['name']]
        pose.rotation_mode = 'XYZ'
        for key in spec.get('keys', []):
            pose.rotation_euler = key['rotation']
            pose.keyframe_insert(data_path='rotation_euler', frame=key['frame'])
    anim = rig.animation_data
    bag = anim.action.layers[0].strips[0].channelbag(anim.action_slot)
    for curve in bag.fcurves:
        for point in curve.keyframe_points:
            point.interpolation = 'LINEAR'
        curve.update()

    modifier = obj.modifiers.new('Rig', 'ARMATURE')
    modifier.object = rig
    modifier.use_deform_preserve_volume = skin['mode'] == 'dual_quaternion'
    rows = []
    for request in case['inspect']:
        bpy.context.scene.frame_set(request['frame'])
        evaluated = obj.evaluated_get(bpy.context.evaluated_depsgraph_get()).data
        result = dict(vertices=[list(v.co) for v in evaluated.vertices],
                      edges=sorted(sorted(e.vertices) for e in evaluated.edges),
                      faces=[list(f.vertices) for f in evaluated.polygons])
        rows.append(dict(id=obj.name, frame=request['frame'], mesh=result))
    return dict(version=1, results=rows)


source, out = map(Path, sys.argv[sys.argv.index('--') + 1:])
out.write_text(json.dumps(main(json.loads(source.read_text())), indent=2, allow_nan=False) + '\n')
