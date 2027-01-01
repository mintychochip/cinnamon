"""Compare synthetic deformation cases with Blender's public evaluated mesh API."""
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile


POINTS = [(-2, -3, -4), (2, 3, 4), (1, 1, 1), (0.5, 0, 0), (0, 0.5, 0), (0, 0, 0.5)]
FACES = [(0, 1, 2), (2, 1, 3), (3, 4, 5)]
MASK = [1, 0.75, 0.5, 0, 0.25, 1]
SIMPLE = ('twist', 'bend', 'taper', 'stretch')
CASES = [dict(mode=mode, axis=axis, factor=0.8, limits=[0.25, 0.75])
         for mode in SIMPLE for axis in 'XYZ'] + [
    dict(mode='smooth', factor=0.6, iterations=3),
    dict(mode='displace', axis='Y', strength=0.75, mid_level=0.25),
    dict(mode='cast', factor=0.6, size=1.25),
    dict(mode='wave', speed=0.25, width=1, narrowness=2, height=1),
]


def oracle(path):
    import bpy
    bpy.context.scene.frame_set(3)
    data = bpy.data.meshes.new('test')
    data.from_pydata(POINTS, [], FACES)
    obj = bpy.data.objects.new('probe', data)
    bpy.context.collection.objects.link(obj)
    group = obj.vertex_groups.new(name='weight')
    for i, w in enumerate(MASK):
        group.add([i], w, 'REPLACE')
    results = []
    for case in CASES:
        params = case.copy()
        mode = params.pop('mode')
        kind = 'SIMPLE_DEFORM' if mode in SIMPLE else mode.upper()
        mod = obj.modifiers.new('probe', kind)
        mod.vertex_group = group.name
        if mode in SIMPLE:
            mod.deform_method = mode.upper()
            mod.deform_axis = params.pop('axis')
        elif mode == 'displace':
            mod.direction = params.pop('axis')
        elif mode == 'cast':
            mod.cast_type = 'SPHERE'
            mod.use_radius_as_size = False
        elif mode == 'wave':
            mod.use_cyclic = False
        for key, value in params.items():
            setattr(mod, key, value)
        evaluated = obj.evaluated_get(bpy.context.evaluated_depsgraph_get())
        results.append([list(v.co) for v in evaluated.data.vertices])
        obj.modifiers.clear()
    Path(path).write_text(json.dumps(results))


def compare(exe, folder):
    reference = folder / 'reference.json'
    subprocess.run(['blender', '-b', '--factory-startup', '--disable-autoexec', '--offline-mode', '--python-exit-code', '1',
                    '--python', __file__, '--', reference], check=True, timeout=60)
    job = dict(version=1, operations=[], inspect=[])
    for i, case in enumerate(CASES):
        name = f'probe{i}'
        job['operations'].extend([dict(op='mesh', id=name, vertices=POINTS, faces=FACES),
                                  dict(op='deform', id=name, weights=MASK, **case)])
        job['inspect'].append(dict(id=name, frame=3, outputs=['mesh']))
    source = folder / 'job.json'
    source.write_text(json.dumps(job))
    subprocess.run([exe, 'run', source, '--out', folder], check=True, timeout=60)
    got = json.loads((folder / 'result.json').read_text())['results']
    expected = json.loads(reference.read_text())
    for case, result, points in zip(CASES, got, expected, strict=True):
        for i, (a, b) in enumerate(zip(result['mesh']['vertices'], points, strict=True)):
            if not all(math.isclose(x, y, rel_tol=1e-5, abs_tol=1e-6)
                       for x, y in zip(a, b, strict=True)):
                raise AssertionError(f'{case} vertex {i}: got {a}, expected {b}')
    print(f'deform: {len(CASES)} weighted Blender cases passed')


if __name__ == '__main__':
    if '--' in sys.argv:
        oracle(sys.argv[-1])
    else:
        with tempfile.TemporaryDirectory() as tmp:
            compare(sys.argv[1], Path(tmp))
