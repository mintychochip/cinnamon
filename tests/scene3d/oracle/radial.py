"""Reference for wire loops, disc fills and subdivided icosahedra."""
import json
from pathlib import Path
import sys
import bpy

source, out = map(Path, sys.argv[sys.argv.index('--') + 1:])
results = []
for op in json.loads(source.read_text())['operations']:
    if op['op'] == 'circle':
        fill = {'fan': 'TRIFAN', 'ngon': 'NGON', 'none': 'NOTHING'}[op['fill']]
        bpy.ops.mesh.primitive_circle_add(vertices=op['segments'], radius=op['radius'], fill_type=fill)
    elif op['op'] == 'icosphere':
        bpy.ops.mesh.primitive_ico_sphere_add(subdivisions=op['subdivisions'], radius=op['radius'])
    else:
        raise ValueError(op)
    data = bpy.context.object.data
    mesh = dict(vertices=[list(v.co) for v in data.vertices], edges=sorted(sorted(e.vertices) for e in data.edges),
                faces=[list(p.vertices) for p in data.polygons])
    results.append(dict(id=op['id'], frame=1, mesh=mesh))
out.write_text(json.dumps(dict(version=1, results=results), allow_nan=False))
