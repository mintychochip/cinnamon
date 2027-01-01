"""Generated interoperability checks for pose edits, inspection and native export."""
import json
import math
from pathlib import Path
import struct
import subprocess
import zipfile
import crate


def run(binary: Path, root: Path):
    d = root / 'advanced'
    d.mkdir()

    def call(*args, fail=False):
        result = subprocess.run([binary, 'modeling', *args], cwd=d, text=True,
                                capture_output=True, timeout=30)
        if result.returncode != int(fail) or 'leaked' in result.stderr:
            raise ValueError(f'{args}: {result.returncode} {result.stderr}')
        return json.loads(result.stdout) if result.stdout else {}

    band = call('band', '18.2', '1.8', '6', 'band.step')
    assert math.isclose(band['volume_mm3'], math.pi * 6 * (10.9**2 - 9.1**2))
    assert call('tree', 'band.step')['nodes'][0]['name'] == 'Straight circular band'
    assert call('validate', 'band.step')['passed']
    dims = call('slice', 'band.step', 'z')['section']
    assert len(dims['spans']) == 2 and all(math.isclose(s, 21.8) for s in dims['spans'])
    assert dims['contours']['holes'] == 1
    assert abs(dims['contours']['min_wall_gap'] - 1.8) < .02
    spec = dict(units='mm', ring={'inner_diameter': 18.2, 'axial_width': 6}, tolerance=.001, closed=True)
    (d / 'fit.json').write_text(json.dumps(spec))
    assert call('verify', 'band.step', 'fit.json')['passed']
    call('band', '19', '1.8', '6', 'other.step')
    assert not call('verify', 'other.step', 'fit.json', fail=True)['passed']
    call('band', '21', '1', '6', 'band.step', fail=True)
    (d / 'cross.obj').write_text('v -1 0 0\nv 1 0 0\nv 0 2 0\nv 0 1 -1\nv 0 1 1\nv 0 -1 0\nf 1 2 3\nf 4 5 6\n')
    assert call('validate', 'cross.obj', fail=True)['self_intersections'] == 1
    print('Analytic STEP: volume, tree, topology, cuts, crossings, fit and rejection OK')

    arm = root / 'moving arm.bbmodel'
    opts = ['--select', 'arm', '--clip', 'wave', '--time', '1', '--scale', '2,3,4',
            '--rotate', '0,0,90', '--move', '4,5,6']
    posed = call('inspect', arm, *opts)['mesh']
    assert all(abs(a-b) < 1e-6 for a,b in zip(posed['extent'], (3,2,4)))
    for ext in ('obj', 'stl', 'usda', 'gltf', 'glb'):
        target = 'posed.' + ext
        call('export', arm, target, *opts)
        actual = call('inspect', target)['mesh']
        assert actual['triangles'] == 12
        for a, b in zip(posed['bounds'], actual['bounds']):
            assert all(abs(x-y) < 1e-5 for x,y in zip(a,b)), (ext, a, b)
        call('export', arm, target, fail=True)
    assert call('inspect', arm, '--explode', '1')['mesh']['extent'][0] == 7
    print('Pose: selected animated subtree, scale, rotation, translation, explosion and five exports OK')

    # Resolve resources from the common assets directory, not just beside the JSON.
    assets = d / 'assets'
    for directory in ('pack/models/item', 'kit/models/block', 'pack/textures/item'):
        (assets / directory).mkdir(parents=True)
    tex = (root / 'textures' / 'split.png').read_bytes()
    (assets / 'pack/textures/item/paint.png').write_bytes(tex)
    (assets / 'kit/models/block/base.json').write_text(json.dumps({
        'parent': 'minecraft:block/cube_all', 'textures': {'all': '#surface'}}))
    item = assets / 'pack/models/item/case.json'
    item.write_text(json.dumps({'parent': 'kit:block/base', 'textures': {'surface': 'pack:item/paint'}}))
    assert call('inspect', item)['mapped_triangles'] == 12
    print('Minecraft Java: nested parent, namespaced alias and PNG OK')

    # Wireframe/material comparison must actually exercise the rasterizer.
    sample = root / 'textures' / 'cube.gltf'
    for mode in ('solid', 'material'):
        call('render', sample, mode + '.ppm', '--mode', mode)
    assert (d / 'material.ppm').read_bytes() != (d / 'solid.ppm').read_bytes()
    print('Material mode differs from solid on textured glTF OK')

    layer = '#usda 1.0\n( upAxis = "Z" metersPerUnit = 1 )\ndef Mesh "Plate" {\n' \
            'point3f[] points = [(0,0,0),(2,0,0),(0,1,0)]\n' \
            'int[] faceVertexCounts = [3]\nint[] faceVertexIndices = [0,1,2]\n}\n'
    with zipfile.ZipFile(d / 'model.usdz', 'w', compression=zipfile.ZIP_STORED) as archive:
        info = zipfile.ZipInfo('root.usda')
        extra = 64 - 30 - len(info.filename) - 4
        info.extra = struct.pack('<HH', 0x1986, extra) + bytes(extra)
        archive.writestr(info, layer)
    assert call('inspect', 'model.usdz', '--select', 'Plate')['mesh']['extent'] == [2, 1, 0]
    (d / 'binary.usdc').write_bytes(crate.layer())
    assert call('inspect', 'binary.usdc')['mesh']['extent'] == [2, 1, 0]
    with zipfile.ZipFile(d / 'binary.usdz', 'w') as archive:
        info.filename = 'root.usdc'
        archive.writestr(info, crate.layer())
    assert call('inspect', 'binary.usdz', '--select', '/Plate')['mesh']['triangles'] == 2
    (d / 'broken.usdc').write_bytes(crate.layer()[:-12])
    call('inspect', 'broken.usdc', fail=True)
    print('USD: binary crate, stored USDA/USDC packages, selection and malformed TOC OK')

    def ints(*values):
        return struct.pack('<' + 'i'*len(values), *values)

    def chunk(tag, data):
        return tag + ints(len(data), 0) + data

    def pair(key, value):
        return ints(len(key)) + key + ints(len(value)) + value

    def trn(i, name, child, x):
        return chunk(b'nTRN', ints(i, 1) + pair(b'_name', name) + ints(child, -1, -1, 1, 1)
                     + pair(b'_t', f'{x} 0 0'.encode()))

    parts = [chunk(b'SIZE', ints(1, 1, 1)), chunk(b'XYZI', ints(1) + bytes([0, 0, 0, 2])),
             trn(0, b'root', 1, 0), chunk(b'nGRP', ints(1, 0, 2, 2, 3)),
             trn(2, b'left', 4, 0), trn(3, b'right', 4, 3), chunk(b'nSHP', ints(4, 0, 1, 0, 0))]
    data = b''.join(parts)
    (d / 'set.vox').write_bytes(b'VOX ' + ints(150) + b'MAIN' + ints(0, len(data)) + data)
    assert call('inspect', 'set.vox')['mesh']['extent'] == [4, 1, 1]
    assert call('inspect', 'set.vox', '--select', 'right')['mesh']['triangles'] == 12
    print('MagicaVoxel: hierarchy, named instance and placement OK')
