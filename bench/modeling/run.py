"""Generate original modeling fixtures and exercise Cinnamon's local CLI."""

import argparse
import formats
import textures
import workflow
import advanced
import json
import math
from pathlib import Path
import re
import struct
import subprocess
import tempfile


SEGMENTS = 48
OUTER, INNER, HEIGHT = 20, 12, 6  # millimetres


def ring():
    # Per station: bottom outside, bottom inside, top outside, top inside.
    points, faces = [], []
    for i in range(SEGMENTS):
        theta = math.tau * i / SEGMENTS
        for z in (0, HEIGHT):
            for r in (OUTER, INNER):
                points.append((round(r * math.cos(theta), 6), round(r * math.sin(theta), 6), z))
        a, b = 4 * i, 4 * ((i + 1) % SEGMENTS)
        faces.extend([(a, b, b+2, a+2), (a+1, a+3, b+3, b+1),
                      (a+2, b+2, b+3, a+3), (a, a+1, b+1, b)])
    return points, faces


def step(points, faces):
    entities = []

    def add(value):
        ref = f'#{len(entities) + 1}'
        entities.append(f'{ref}={value};')
        return ref

    vertices = [add(f"CARTESIAN_POINT('',({x:.6f},{y:.6f},{z:.6f}))") for x, y, z in points]
    sides = []
    for face in faces:
        refs = ','.join(vertices[i] for i in face)
        loop = add(f"POLY_LOOP('',({refs}))")
        bound = add(f"FACE_OUTER_BOUND('',{loop},.T.)")
        sides.append(add(f"FACE('',({bound}))"))
    shell = add(f"CLOSED_SHELL('',({','.join(sides)}))")
    body = add(f"FACETED_BREP('spacer',{shell})")
    mm = add('(LENGTH_UNIT() NAMED_UNIT(*) SI_UNIT(.MILLI.,.METRE.))')
    rad = add('(NAMED_UNIT(*) PLANE_ANGLE_UNIT() SI_UNIT($,.RADIAN.))')
    sr = add('(NAMED_UNIT(*) SI_UNIT($,.STERADIAN.) SOLID_ANGLE_UNIT())')
    context = add(f"(GEOMETRIC_REPRESENTATION_CONTEXT(3) GLOBAL_UNIT_ASSIGNED_CONTEXT(({mm},{rad},{sr})) REPRESENTATION_CONTEXT('',''))")
    add(f"FACETED_BREP_SHAPE_REPRESENTATION('',({body}),{context})")
    return """ISO-10303-21;
HEADER;
FILE_DESCRIPTION(('Faceted spacer'),'2;1');
FILE_NAME('ring.step','2026-01-01T00:00:00',('Cinnamon'),('Cinnamon'),'benchmark','benchmark','');
FILE_SCHEMA(('AUTOMOTIVE_DESIGN'));
ENDSEC;
DATA;
""" + '\n'.join(entities) + '\nENDSEC;\nEND-ISO-10303-21;\n'


def stl(points, faces):
    data = bytearray(struct.pack('<80sI', b'spacer', 2 * len(faces)))
    for a, b, c, d in faces:
        for i, j, k in ((a, b, c), (a, c, d)):
            p, q, r = points[i], points[j], points[k]
            x, y, z = (v - u for u, v in zip(p, q))
            h, l, m = (v - u for u, v in zip(p, r))
            n = (y*m - z*l, z*h - x*m, x*l - y*h)
            normal = tuple(t / math.hypot(*n) for t in n)
            data.extend(struct.pack('<12fH', *normal, *p, *q, *r, 0))
    return data


def voxel():
    def chunk(tag, content, children=b''):
        return struct.pack('<4sII', tag, len(content), len(children)) + content + children

    size = chunk(b'SIZE', struct.pack('<III', 1, 1, 1))
    cells = chunk(b'XYZI', struct.pack('<I4B', 1, 0, 0, 0, 5))
    return struct.pack('<4sI', b'VOX ', 150) + chunk(b'MAIN', b'', size + cells)


def generate(root):
    points, faces = ring()
    (root / 'ring.step').write_text(step(points, faces), encoding='ascii')
    obj = [f'v {x:.6f} {y:.6f} {z:.6f}' for x, y, z in points]
    obj.extend('f ' + ' '.join(str(i + 1) for i in face) for face in faces)
    (root / 'ring.obj').write_text('\n'.join(obj) + '\n', encoding='ascii')
    (root / 'ring.stl').write_bytes(stl(points, faces))
    (root / 'cell.vox').write_bytes(voxel())
    (root / 'truncated.vox').write_bytes(voxel()[:-3])

    def save(name, model):
        (root / name).write_text(json.dumps(model, indent=2) + '\n', encoding='ascii')

    directions = 'north south west east up down'.split()
    box = {'from': [0, 0, 0], 'to': [8, 6, 4]}
    uid = '2406ff30-753e-4714-8b92-0f878f850e4d'
    save('brick.bbmodel', {
        'meta': {'format_version': '4.10', 'model_format': 'free'}, 'name': 'brick',
        'elements': [dict(box, type='cube', name='brick', uuid=uid,
                          faces={side: {'uv': [0, 0, 8, 6]} for side in directions})],
        'outliner': [uid], 'textures': [],
    })
    save('brick.json', {
        'textures': {'all': 'benchmark:block/brick'},
        'elements': [dict(box, faces={side: {'texture': '#all'} for side in directions})],
    })
    save('brick.geo.json', {
        'format_version': '1.12.0',
        'minecraft:geometry': [{
            'description': {'identifier': 'geometry.brick', 'texture_width': 32, 'texture_height': 32},
            'bones': [{'name': 'root', 'pivot': [0, 0, 0],
                       'cubes': [{'origin': box['from'], 'size': box['to'], 'uv': [0, 0]}]}],
        }],
    })


def check(ok, message):
    if not ok:
        raise ValueError(message)


def preview(path):
    data = path.read_bytes()
    header = re.match(rb'P6\s+(\d+)\s+(\d+)\s+255(?:\r\n|\s)', data)
    if not header:
        raise ValueError(f'{path.name}: expected an 8-bit P6 preview')
    w, h = map(int, header.groups())
    pixels = data[header.end():]
    check(w >= 6 and h >= 6 and len(pixels) == 3*w*h, f'{path.name}: invalid raster size')
    masks = []
    for y0, y1 in ((0, h//2), (h//2, h)):
        for x0, x1 in ((0, w//2), (w//2, w)):
            # Exclude dividers; use the corner as background, independent of material.
            tile = b''.join(pixels[3*(y*w+x0+1):3*(y*w+x1-1)] for y in range(y0+1, y1-1))
            bg = tuple(tile[:3])
            mask = bytes(rgb != bg for rgb in struct.iter_unpack('3B', tile))
            check(sum(mask) > len(mask)*0.01, f'{path.name}: empty quadrant {len(masks)+1}')
            masks.append(mask)
    return (w, h), masks


def compare(path, baseline, candidate):
    size, masks = candidate
    check(size == baseline[0], f'{path.name}: preview dimensions differ from STEP')
    for i, (a, b) in enumerate(zip(baseline[1], masks), 1):
        intersection = sum(x & y for x, y in zip(a, b))
        overlap = intersection / (sum(a) + sum(b) - intersection)
        check(overlap >= 0.98, f'{path.name}: quadrant {i} silhouette IoU {overlap:.3f} < 0.98')


def run(binary, root):
    inputs = root / 'inputs'
    inputs.mkdir()
    generate(inputs)

    def snapshot():
        return {p.name: p.read_bytes() for p in inputs.iterdir()}

    original = snapshot()

    def invoke(action, path, *output, reject=False):
        cmd = [binary, 'modeling', action, path, *output]
        result = subprocess.run(cmd, capture_output=True, cwd=root, timeout=30)
        check(snapshot() == original, f'{action} {path.name}: input directory changed')
        if reject:
            check(0 < result.returncode < 128, f'{path.name}: expected rejection, got {result.returncode}')
        else:
            check(result.returncode == 0, f'{action} {path.name}: {result.stderr.decode(errors="replace")}')
        return result.stdout

    cases = [
        ('ring.step', [40, 40, 6], 384),
        ('ring.obj', [40, 40, 6], 384),
        ('ring.stl', [40, 40, 6], 384),
        # Y-up assets become Z-up in the shared preview scene.
        ('brick.bbmodel', [8, 4, 6], 12),
        ('brick.json', [8, 4, 6], 12),
        ('brick.geo.json', [8, 4, 6], 12),
        ('cell.vox', [1, 1, 1], 12),
    ]
    baseline = None
    for name, extent, triangles in cases:
        source = inputs / name
        report = json.loads(invoke('inspect', source))
        mesh = report['mesh']
        actual = mesh['extent']
        check(len(actual) == 3 and all(math.isclose(x, y, abs_tol=1e-4) for x, y in zip(actual, extent)),
              f'{name}: expected extent {extent}, got {actual}')
        check(report['skipped_faces'] == 0 and mesh['triangles'] == triangles,
              f'{name}: expected {triangles} triangles, no skipped faces; got {report}')
        output = root / (name + '.ppm')
        invoke('render', source, output)
        image = preview(output)
        if name == 'ring.step':
            baseline = image
        elif name.startswith('ring.'):
            if baseline is None:
                raise ValueError("Missing STEP baseline")
            compare(output, baseline, image)
        if name.startswith("ring."):
            invoke("check", source)
            estimate = json.loads(invoke("ring", source))["estimate"]
            expected = dict(inner_diameter=24, outer_diameter=40, radial_thickness=8, axial_width=6)
            for field, value in expected.items():
                check(math.isclose(estimate[field], value, abs_tol=1e-4), f"{name}: {field} mismatch")
        print(f"{name}: {report['format']} {report['units']} {actual}, {triangles} triangles, quad OK")
    invoke('inspect', inputs / 'truncated.vox', reject=True)
    spacer = inputs / "ring.step"
    invoke("ring", inputs / "brick.bbmodel", reject=True)
    invoke("render", spacer, spacer, reject=True)
    opened = root / "open.obj"
    opened.write_text("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n")
    check(json.loads(invoke("check", opened, reject=True))["mesh"]["boundary_edges"] == 3,
          "open triangle must fail the edge check")
    thicker = root / "thicker.step"
    points, faces = ring()
    thicker.write_text(step([(x, y, z * 2) for x, y, z in points], faces))
    change = json.loads(invoke("diff", spacer, thicker))
    check(not change["same_geometry_fingerprint"] and change["extent_delta"] == [0, 0, 6],
          "the revision changed only the axial extent")
    print("Ring measurements, revision diff, malformed input and no-overwrite checks OK.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path, nargs='?',
                        default=Path(__file__).resolve().parents[2] / 'zig-out/bin/cinnamon')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='cinnamon-modeling-') as folder:
        run(args.binary.resolve(), Path(folder))
        formats.run(args.binary.resolve(), Path(folder), preview)
        textures.run(args.binary.resolve(), Path(folder))
        workflow.run(args.binary.resolve(), Path(folder))
        advanced.run(args.binary.resolve(), Path(folder))


if __name__ == '__main__':
    main()
