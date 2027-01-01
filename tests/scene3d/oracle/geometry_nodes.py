"""Evaluate the geometry_nodes v1 probe using Blender's public node API."""
import json
from pathlib import Path
import sys

import bpy


def build_group(graph):
    group = bpy.data.node_groups.new(graph['id'], 'GeometryNodeTree')
    for direction in ('INPUT', 'OUTPUT'):
        group.interface.new_socket(name='Geometry', in_out=direction, socket_type='NodeSocketGeometry')
    new = group.nodes.new
    link = group.links.new
    sockets = {}
    for spec in graph['nodes']:
        op = spec['op']
        args = [sockets[key] for key in spec.get('inputs', [])]
        if op == 'input':
            out = new('NodeGroupInput').outputs['Geometry']
        elif op == 'position':
            out = new('GeometryNodeInputPosition').outputs['Position']
        elif op == 'time':
            out = new('GeometryNodeInputSceneTime').outputs['Seconds']
        elif op == 'scalar':
            out = new('ShaderNodeValue').outputs[0]
            out.default_value = spec['value']
        elif op in ('x', 'combine', 'sin', 'add'):
            if op == 'x':
                node = new('ShaderNodeSeparateXYZ')
            elif op == 'combine':
                node = new('ShaderNodeCombineXYZ')
            else:
                node = new('ShaderNodeMath')
                node.operation = 'SINE' if op == 'sin' else 'ADD'
            for i, source in enumerate(args):
                link(source, node.inputs[i])
            out = node.outputs[0]
        elif op == 'store_attribute':
            node = new('GeometryNodeStoreNamedAttribute')
            node.domain = 'POINT'
            node.data_type = 'FLOAT'
            node.inputs['Name'].default_value = spec['name']
            link(args[0], node.inputs['Geometry'])
            link(args[1], node.inputs['Value'])
            out = node.outputs['Geometry']
        elif op == 'attribute':
            node = new('GeometryNodeInputNamedAttribute')
            node.data_type = 'FLOAT'
            node.inputs['Name'].default_value = spec['name']
            out = node.outputs['Attribute']
        elif op == 'offset':
            node = new('GeometryNodeSetPosition')
            link(args[0], node.inputs['Geometry'])
            link(args[1], node.inputs['Offset'])
            out = node.outputs['Geometry']
        else:
            raise ValueError(op)
        sockets[spec['id']] = out
    link(sockets[graph['output']], new('NodeGroupOutput').inputs['Geometry'])
    return group


def main(case):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    cube, graph = case['operations']
    if cube['op'] != 'cube' or graph['op'] != 'nodes' or cube['id'] != graph['id']:
        raise ValueError('expected a cube followed by its nodes modifier')
    scene = bpy.context.scene
    scene.render.fps = graph['fps']
    bpy.ops.mesh.primitive_cube_add(size=cube['size'])
    obj = bpy.context.object
    obj.modifiers.new('Wave', 'NODES').node_group = build_group(graph)
    names = [n['name'] for n in graph['nodes'] if n['op'] == 'store_attribute']
    rows = []
    for request in case['inspect']:
        scene.frame_set(request['frame'])
        evaluated = obj.evaluated_get(bpy.context.evaluated_depsgraph_get())
        data = evaluated.data
        row = dict(id=cube['id'], frame=request['frame'])
        if 'mesh' in request['outputs']:
            row['mesh'] = dict(
                vertices=[list(v.co) for v in data.vertices],
                faces=[list(f.vertices) for f in data.polygons],
                edges=sorted(sorted(e.vertices) for e in data.edges),
                attributes=[dict(name=a.name, domain=a.domain.lower(), values=[v.value for v in a.data])
                            for a in (data.attributes[name] for name in names)],
            )
        if 'world_bounds' in request['outputs']:
            axes = list(zip(*(evaluated.matrix_world @ v.co for v in data.vertices)))
            row['world_bounds'] = [[fn(axis) for axis in axes] for fn in (min, max)]
        rows.append(row)
    return dict(version=1, results=rows)


source, out = map(Path, sys.argv[sys.argv.index('--') + 1:])
out.write_text(json.dumps(main(json.loads(source.read_text())), indent=2, allow_nan=False) + '\n')
