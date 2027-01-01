"""Exercise the scene3d CLI in a temporary workspace, optionally with Blender."""
import argparse
import json
import math
from pathlib import Path
import struct
import subprocess
import tempfile
import zlib


FORMATS = ('scene.obj', 'scene.stl', 'scene.gltf', 'scene.glb')
CAMERA = dict(width=128, height=128, eye=[4, -6, 4], target=[0, 0, 0], ortho_scale=6)
BOUNDS = [[-1.75, -1.25, -.5], [1.5, 1.5, 1]]


def check(ok, message):
    if not ok:
        raise AssertionError(message)


def close(actual, expected, label):
    if isinstance(expected, list):
        check(len(actual) == len(expected), f'{label}: wrong length: {actual}')
        for i, (a, e) in enumerate(zip(actual, expected)):
            close(a, e, f'{label}[{i}]')
    else:
        check(math.isclose(actual, expected, abs_tol=1e-5), f'{label}: {actual} != {expected}')


def inspect(name, frame, *outputs):
    return dict(id=name, frame=frame, outputs=outputs)


def run(exe, root, name, operations, requests, *, source=None, reject=False, **options):
    # Keep cwd, case directory and output distinct to check relative import resolution.
    case = (source or root / 'cases') / f'{name}.json'
    case.write_text(json.dumps(dict(version=1, operations=operations, inspect=requests, **options)))
    out = root / name
    proc = subprocess.run([exe, 'run', case, '--out', out], cwd=root, timeout=30,
                          capture_output=True, text=True)
    if reject:
        check(proc.returncode > 0 and json.loads(proc.stderr).get('error'),
              f'{name}: expected structured rejection of {case.read_text()}: {proc.stderr}')
        return
    check(proc.returncode == 0, f'{name}: {proc.stderr or proc.stdout}')
    artifact = json.loads((out / 'result.json').read_text())
    rows = artifact['results']
    check(artifact['version'] == 1 and len(rows) == len(requests), f'{name}: {artifact}')
    for row, request in zip(rows, requests):
        check((row['id'], row['frame']) == (request['id'], request['frame']), f'{name}: {row}')
    return rows


def paeth(left, up, corner):
    estimate = left + up - corner
    return min((left, up, corner), key=lambda n: abs(n - estimate))


def png(path):
    """Decode non-interlaced RGB(A)8, comparing pixels rather than file metadata."""
    data = path.read_bytes()
    check(data[:8] == b'\x89PNG\r\n\x1a\n', f'{path}: not PNG')
    pos = 8
    compressed = bytearray()
    channels = None
    while True:
        size, tag = struct.unpack_from('>I4s', data, pos)
        end = pos + 8 + size
        payload = data[pos + 8:end]
        crc, = struct.unpack_from('>I', data, end)
        check(zlib.crc32(data[pos + 4:end]) == crc, f'{path}: corrupt {tag}')
        if tag == b'IHDR':
            w, h, depth, color, compression, filtering, interlace = struct.unpack('>IIBBBBB', payload)
            check((w, h, depth, compression, filtering, interlace) == (128, 128, 8, 0, 0, 0),
                  f'{path}: unexpected header')
            channels = {2: 3, 6: 4}[color]
        elif tag == b'IDAT':
            compressed.extend(payload)
        elif tag == b'IEND':
            check(end + 4 == len(data) and not size and channels, f'{path}: invalid PNG end')
            break
        pos = end + 4
    raw = zlib.decompress(compressed)
    stride = w * channels
    check(len(raw) == h * (stride + 1), f'{path}: bad scanline length')
    previous = bytearray(stride)
    pixels = bytearray()
    for pos in range(0, len(raw), stride + 1):
        mode = raw[pos]
        check(mode <= 4, f'{path}: bad filter {mode}')
        row = bytearray(raw[pos + 1:pos + 1 + stride])
        for i, value in enumerate(row):
            left = row[i - channels] if i >= channels else 0
            up = previous[i]
            corner = previous[i - channels] if i >= channels else 0
            predictor = (0, left, up, (left + up) // 2, paeth(left, up, corner))[mode]
            row[i] = (value + predictor) & 255
        pixels.extend(row)
        previous = row
    colors = [pixels[i:i + channels] for i in range(0, len(pixels), channels)]
    check(sum(c != colors[0] and (channels == 3 or c[3] != 0) for c in colors) > 100,
          f'{path}: no visible geometry')
    return pixels


def model(exe, root):
    # One animated box in front of a stationary two-box array. Export before the
    # first key, but render out of order to catch stale frame caches.
    operations = [
        dict(op='cube', id='a', size=1),
        dict(op='transform', id='a', scale=[1, 1.5, 1], rotation=[0, 0, math.pi / 2]),
        dict(op='keyframe', id='a', frame=2, location=[-1, -.75, 0]),
        dict(op='keyframe', id='a', frame=6, location=[1, -.75, 0]),
        dict(op='cube', id='b', size=1),
        dict(op='array', id='b', count=2, offset=[2, 0, 0]),
        dict(op='transform', id='b', location=[-1, 1, .5]),
        dict(op='cube', id='excluded', size=20),
    ]
    frames = {1: -1, 7: 1, 4: 0, 2: -1, 6: 1}
    requests = [inspect('a', f, 'world_bounds', 'world_matrix') for f in frames]
    requests.append(inspect('b', 1, 'counts'))
    exports = [dict(file=file, frame=1, ids=['a', 'b']) for file in FORMATS]
    renders = [dict(file=f'f{f}.png', frame=f, ids=['a', 'b'], options=CAMERA) for f in frames]
    rows = run(exe, root, 'model', operations, requests, exports=exports, renders=renders)
    for row, (frame, x) in zip(rows, frames.items()):
        close(row['world_bounds'], [[x - .75, -1.25, -.5], [x + .75, -.25, .5]], f'frame {frame}')
        close(row['world_matrix'], [[0, -1.5, 0, x], [1, 0, 0, -.75], [0, 0, 1, 0], [0, 0, 0, 1]],
              f'matrix {frame}')
    check(rows[-1]['counts'] == dict(vertices=16, edges=24, faces=12), rows[-1])
    images = {f: png(root / 'model' / f'f{f}.png') for f in frames}
    check(images[1] == images[2] and images[7] == images[6], 'render did not hold endpoint poses')
    check(len({bytes(images[f]) for f in (2, 4, 6)}) == 3, 'render lost animated poses')
    print('array, transforms, animation and PNG: ok')


def reimport(exe, root, live):
    source = root / 'model'
    for file in FORMATS:
        check((source / file).stat().st_size > 0, f'empty {file}')
        row, = run(exe, root, f'import-{file}', [dict(op='import', id='x', file=file)],
                   [inspect('x', 1, 'world_bounds', 'volume')], source=source)
        close(row['world_bounds'], BOUNDS, file)
        close(row['volume'], 3.5, file)
        print(f'{file} round trip: ok')
    if live:
        adapter = Path(__file__).resolve().parent / 'oracle' / 'reimport.py'
        output = root / 'blender.json'
        subprocess.run(['blender', '--background', '--factory-startup', '--disable-autoexec',
                        '--offline-mode', '--python-exit-code', '1', '--python', adapter, '--',
                        output, *(source / file for file in FORMATS)], cwd=root, timeout=90, check=True)
        measured = json.loads(output.read_text())
        for file in FORMATS:
            close(measured[file]['world_bounds'], BOUNDS, f'Blender {file}')
            check(measured[file]['triangles'] == 36, f'Blender {file}: {measured[file]}')
        print('Blender reimport: ok')
        for ext in ('obj', 'stl', 'gltf', 'glb'):
            row, = run(exe, root, f'blender-{ext}', [dict(op='import', id='x', file='source.' + ext)],
                       [inspect('x', 1, 'world_bounds', 'volume', 'area', 'uvs')], source=root)
            close(row['world_bounds'], [[-.5, 1.5, 2], [2.5, 2.5, 4]], ext)
            close(row['volume'], 6, ext)
            close(row['area'], 22, ext)
            check(len(row['uvs']) == {'obj': 24, 'stl': 0, 'gltf': 36, 'glb': 36}[ext], f'UV count for {ext}')
        print('Blender exports into Zig: ok')


def procedural(exe, root):
    operations = [
        dict(op='mesh', id='b', vertices=[[0, 0, 0], [2, 0, 1]], faces=[]),
        dict(op='array', id='b', count=2, offset=[0, 3, 0]),
        dict(op='cube', id='a', size=1),
        dict(op='transform', id='a', location=[1, 2, 3], scale=[2, 1, 1]),
        dict(op='instances', id='a', points='b'),
    ]
    row, = run(exe, root, 'instances', operations, [inspect('a', 1, 'counts', 'world_bounds')])
    check(row['counts'] == dict(vertices=32, edges=48, faces=24), row)
    close(row['world_bounds'], [[0, 1.5, 2.5], [6, 5.5, 4.5]], 'instances')
    print('instances on evaluated points: ok')


def uv_stack(exe, root):
    # Evaluate two copies, then export the modified mesh with a second object.
    triangle = dict(op="mesh", vertices=[[0, 0, 0], [1, 0, 0], [0, 1, 0]],
                    faces=[[0, 1, 2]], uvs=[[0, 0], [1, 0], [0, 1]])
    operations = [dict(triangle, id="a"), dict(op="array", id="a", count=2, offset=[2, 0, 0]),
                  dict(triangle, id="b"), dict(op="transform", id="b", location=[0, 2, 0])]
    exports = [dict(file="uv." + ext) for ext in ("obj", "gltf", "glb")]
    row, = run(exe, root, "mapping", operations, [inspect("a", 1, "uvs")], exports=exports)
    close(row["uvs"], triangle["uvs"] * 2, "array UVs")
    for export in exports:
        row, = run(exe, root, "read-" + export["file"], [dict(op="import", id="x", **export)],
                   [inspect("x", 1, "counts", "uvs")], source=root / "mapping")
        check(row["counts"]["faces"] == 3, row)
        close(row["uvs"], triangle["uvs"] * 3, "exported UVs")
    print("evaluated UV stack and multi-object export: ok")


def weld_stack(exe, root, live):
    tile = dict(op='mesh', id='tile', vertices=[[0,0,0], [1,0,0], [1,1,0], [0,1,0]],
                faces=[[0,1,2], [0,2,3]], uvs=[[0,0], [1,0], [1,1], [0,0], [1,1], [0,1]])
    ops = [tile, dict(op='duplicate', id='source', source='tile', linked=True),
           dict(op='array', id='tile', count=2, offset=[1,0,0]),
           dict(op='weld', id='tile', distance=.001),
           dict(op='transform', id='source', location=[0,2,0])]
    exports = [dict(file='tiles.' + ext) for ext in ('obj', 'gltf', 'glb')]
    rows = run(exe, root, 'weld', ops, [inspect(i, 1, 'counts', 'uvs') for i in ('tile', 'source')],
               exports=exports)
    check(rows[0]['counts'] == dict(vertices=6, edges=9, faces=4), rows)
    check(rows[1]['counts'] == dict(vertices=4, edges=5, faces=2), rows)
    close(rows[0]['uvs'], tile['uvs'] * 2, 'weld seam')
    close(rows[1]['uvs'], tile['uvs'], 'linked source')
    if live:
        adapter = Path(__file__).resolve().parent / 'oracle' / 'weld.py'
        dest = root / 'weld-reference.json'
        subprocess.run(['blender', '-b', '--factory-startup', '--disable-autoexec', '--offline-mode',
                        '--python-exit-code', '1', '--python', adapter, '--', root / 'cases/weld.json',
                        dest, *(root / 'weld' / e['file'] for e in exports)], check=True, timeout=90)
        reference = json.loads(dest.read_text())
        check(rows[0]['counts'] == reference['counts'], reference)
        for export in exports:
            close(reference[export['file']], reference['expected'], export['file'])
    print('array/weld, linked source and UV seams: ok')


def collisions(exe, root):
    folder = root / 'collision'
    folder.mkdir()
    original = folder / 'source.obj'
    original.write_bytes(b'original')
    run(exe, root, 'collision', [dict(op='cube', id='x')], [], reject=True,
        exports=[dict(file=original.name)])
    check(original.read_bytes() == b'original', 'export replaced original')


def textures(exe, root):
    # Use the first render as a UV-mapped emission texture on a second scene.
    shader = dict(nodes=[dict(op="uv"), dict(op="image", file="f1.png", inputs=[0]),
                         dict(op="scalar", value=1)], base_color=1, emission=2)
    ops = [dict(op="mesh", id="panel", vertices=[[-1,-1,0],[1,-1,0],[1,1,0],[-1,1,0]],
                faces=[[0,1,2,3]], uvs=[[0,0],[1,0],[1,1],[0,1]]),
           dict(op="material", id="panel", color=[0,0,0], surface=dict(shader=shader))]
    camera = dict(width=128, height=128, eye=[0,0,4], target=[0,0,0], up=[0,1,0], ortho_scale=2)
    request = dict(file="copy.png", options=camera, pathtrace=dict(samples=2, bounces=0, sun=0))
    run(exe, root, "texture", ops, [], renders=[request], source=root / "model")
    source = png(root / "model/f1.png")
    output = png(root / "texture/copy.png")
    error = sum(abs(a-b) for a,b in zip(source, output, strict=True)) / len(output)
    check(error < 3, f"texture mapping diverged: {error}")
    print("PNG decode, UV sampling and emission: ok")


def invalid_names(exe, root):
    for kind, ext in [('exports', 'obj'), ('renders', 'png')]:
        for i, stem in enumerate(['../escape', 'sub/name', 'sub\\name', str(root / 'absolute')]):
            name = f'{kind}-{i}'
            out = root / name
            (out / 'sub').mkdir(parents=True)
            item = dict(file=f'{stem}.{ext}', ids=['a'], frame=1)
            if kind == 'renders':
                item['options'] = CAMERA
            run(exe, root, name, [dict(op='cube', id='a', size=1)], [], reject=True, **{kind: [item]})
            check(not (out / item['file']).exists(), f'wrote forbidden output {item}')
    (root / 'cases' / 'unsupported.xyz').write_bytes((root / 'model' / 'scene.obj').read_bytes())
    for i, file in enumerate(['missing.obj', 'unsupported.xyz']):
        run(exe, root, f'bad-import-{i}', [dict(op='import', id='x', file=file)], [], reject=True)
    print('invalid IO names: ok')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('exe', type=Path)
    parser.add_argument('--live', action='store_true', help='also reimport exports in Blender')
    args = parser.parse_args()
    exe = args.exe.resolve()
    with tempfile.TemporaryDirectory(prefix='scene3d-') as directory:
        root = Path(directory)
        (root / 'cases').mkdir()
        model(exe, root)
        reimport(exe, root, args.live)
        procedural(exe, root)
        uv_stack(exe, root)
        textures(exe, root)
        invalid_names(exe, root)
        collisions(exe, root)
        weld_stack(exe, root, args.live)


if __name__ == '__main__':
    main()
