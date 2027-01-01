"""Original split-color cubes for the offline modeling texture benchmark."""

import base64
import json
from pathlib import Path
import struct
import subprocess
import zlib


POINTS = [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0),
          (0, 0, 1), (1, 0, 1), (1, 1, 1), (0, 1, 1)]
FACES = [(0, 3, 2, 1), (4, 5, 6, 7), (0, 1, 5, 4),
         (3, 7, 6, 2), (0, 4, 7, 3), (1, 2, 6, 5)]
UV = [(0, 0), (1, 0), (1, 1), (0, 1)]


def png():
    def chunk(tag, data):
        return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data))

    header = struct.pack('>IIBBBBB', 16, 16, 8, 6, 0, 0, 0)
    row = b'\0' + bytes((255, 0, 0, 255)) * 8 + bytes((0, 255, 0, 255)) * 8
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) + chunk(b'IDAT', zlib.compress(row * 16))
            + chunk(b'IEND', b''))


def gltf(root):
    # Duplicate corners to keep UV seams independent on every face.
    corners = [(face[i], i) for face in FACES for i in (0, 1, 2, 0, 2, 3)]
    positions = b''.join(struct.pack('<3f', *POINTS[v]) for v, _ in corners)
    coords = b''.join(struct.pack('<2f', *UV[i]) for _, i in corners)
    data = positions + coords
    (root / 'cube.bin').write_bytes(data)
    return {
        'asset': {'version': '2.0'}, 'scene': 0, 'scenes': [{'nodes': [0]}], 'nodes': [{'mesh': 0}],
        'meshes': [{'primitives': [{'attributes': {'POSITION': 0, 'TEXCOORD_0': 1}, 'material': 0}]}],
        'materials': [{'pbrMetallicRoughness': {'baseColorTexture': {'index': 0}}}],
        'textures': [{'source': 0}], 'images': [{'uri': 'split.png'}],
        'accessors': [{'bufferView': 0, 'componentType': 5126, 'count': len(corners), 'type': 'VEC3',
                       'min': [0, 0, 0], 'max': [1, 1, 1]},
                      {'bufferView': 1, 'componentType': 5126, 'count': len(corners), 'type': 'VEC2'}],
        'bufferViews': [{'buffer': 0, 'byteLength': len(positions)},
                        {'buffer': 0, 'byteOffset': len(positions), 'byteLength': len(coords)}],
        'buffers': [{'uri': 'cube.bin', 'byteLength': len(data)}],
    }


def generate(root: Path):
    image = png()
    (root / 'split.png').write_bytes(image)
    (root / 'cube.mtl').write_text('newmtl split\nKd 1 1 1\nmap_Kd split.png\n', encoding='ascii')
    obj = ['mtllib cube.mtl'] + [f'v {x} {y} {z}' for x, y, z in POINTS]
    obj.extend(f'vt {u} {v}' for u, v in UV)
    obj.append('usemtl split')
    for face in FACES:
        obj.append('f ' + ' '.join(f'{v+1}/{i+1}' for i, v in enumerate(face)))
    (root / 'cube.obj').write_text('\n'.join(obj) + '\n', encoding='ascii')
    sources = [root / 'cube.obj']

    def save(name, model):
        source = root / name
        source.write_text(json.dumps(model), encoding='ascii')
        sources.append(source)

    save('cube.gltf', gltf(root))
    sides = 'north south west east up down'.split()

    def box(texture):
        return {'from': [0, 0, 0], 'to': [16, 16, 16],
                'faces': {side: {'uv': [0, 0, 16, 16], 'texture': texture} for side in sides}}

    save('java.json', {'textures': {'all': 'split'}, 'elements': [box('#all')]})
    uid = 'ad17017a-ac78-447b-a930-5e19126acadc'
    save('cube.bbmodel', {
        'meta': {'format_version': '4.10', 'model_format': 'free', 'box_uv': False},
        'name': 'cube', 'resolution': {'width': 16, 'height': 16},
        'elements': [dict(box(0), name='cube', type='cube', uuid=uid)], 'outliner': [uid],
        'textures': [{'id': '0', 'name': 'split.png', 'mode': 'bitmap',
                      'source': 'data:image/png;base64,' + base64.b64encode(image).decode('ascii')}],
    })
    cube = {'origin': [0, 0, 0], 'size': [16, 16, 16],
            'uv': {side: {'uv': [0, 0], 'uv_size': [16, 16]} for side in sides}}
    save('split.geo.json', {
        'format_version': '1.12.0',
        'minecraft:geometry': [{
            'description': {'identifier': 'geometry.split', 'texture_width': 16, 'texture_height': 16},
            'bones': [{'name': 'root', 'pivot': [0, 0, 0], 'cubes': [cube]}],
        }],
    })
    return sources


def check_texture(path: Path):
    data = path.read_bytes()
    header = b'P6\n960 640\n255\n'
    if not data.startswith(header) or len(data) != len(header) + 960 * 640 * 3:
        raise ValueError(f'{path.name}: expected 960x640 P6 raster')
    pixels = memoryview(data)[len(header):]
    # Lighting scales intensity. Require broad regions of BOTH pure hues in
    # every view, not just one sampled texel, an average or a material tint.
    for view, x, y in [('iso', 0, 0), ('front', 480, 0), ('right', 0, 320), ('top', 480, 320)]:
        red = green = 0
        for row in range(y, y + 320):
            start = 3 * (960 * row + x)
            for r, g, b in struct.iter_unpack('3B', pixels[start:start + 3 * 480]):
                if r >= 80 and g == b == 0:
                    red += 1
                elif g >= 80 and r == b == 0:
                    green += 1
        if min(red, green) < 0.02 * 480 * 320:
            raise ValueError(f'{path.name}: {view} missing split texture ({red} red, {green} green pixels)')


def run(binary: Path, root: Path):
    folder = root.resolve() / 'textures'
    folder.mkdir()
    for source in generate(folder):
        flags = ["--texture", "split.png"] if source.name == "split.geo.json" else []
        output = folder / (source.name + '.ppm')
        subprocess.run([binary.resolve(), 'modeling', 'render', source, output, *flags], cwd=folder,
                       check=True, timeout=30, stdout=subprocess.DEVNULL)
        check_texture(output)
        print(f'{source.name}: split texture in all four views OK')
