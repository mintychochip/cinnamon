"""Offline smoke fixtures for Cinnamon's other CAD preview readers."""

import json
from pathlib import Path
import struct
import subprocess
import zlib
from zipfile import ZipFile, ZipInfo


POINTS = ((0, 0, 0), (8, 0, 0), (0, 6, 0), (0, 0, 4))
FACES = ((0, 2, 1), (0, 1, 3), (0, 3, 2), (1, 2, 3))


def iges():
    # Sweep a diagonal segment along a second diagonal so no view is edge-on.
    records = [('S', 'Sloping panel'), ('G', ',,4Htest,5Hpanel,3Hcmn,3Hcmn,32,38,6,308,15,3Hcmn,1.,2,2HMM;')]
    params = []
    for i, (kind, data) in enumerate([(110, '0.,0.,0.,8.,0.,1.'), (122, '1,0.,6.,3.')]):
        fields = (kind, i+1, 0, 0, 0, 0, 0, 0, '00010000' if i == 0 else '00000000')
        records.append(('D', ''.join(f'{v:>8}' for v in fields)))
        records.append(('D', ''.join(f'{v:>8}' for v in (kind, 0, 0, 1, 0, '', '', '', 0))))
        text = f'{kind},{data};'
        params.append(('P', f'{text:<64}{2*i+1:8}'))
    counts = dict.fromkeys('SGDPT', 0)
    lines = []
    for section, body in records + params + [('T', 'S      1G      1D      4P      2')]:
        counts[section] += 1
        lines.append(f'{body:<72}{section}{counts[section]:7}\n')
    return ''.join(lines)


def dxf():
    rows = ['0', 'SECTION', '2', 'ENTITIES']
    for a, b, c in FACES:
        rows.extend(['0', '3DFACE', '8', '0'])
        for i, vertex in enumerate((a, b, c, c)):
            for code, coord in zip((10, 20, 30), POINTS[vertex]):
                rows.extend([str(code+i), str(coord)])
    return '\n'.join(rows + ['0', 'ENDSEC', '0', 'EOF', ''])


def manufacturing(root):
    vertices = ''.join(f'<vertex><coordinates><x>{x}</x><y>{y}</y><z>{z}</z></coordinates></vertex>'
                       for x, y, z in POINTS)
    faces = ''.join(f'<triangle><v1>{a}</v1><v2>{b}</v2><v3>{c}</v3></triangle>' for a, b, c in FACES)
    (root / 'solid.amf').write_text(
        f'<amf unit="millimeter"><object id="1"><mesh><vertices>{vertices}</vertices>'
        f'<volume>{faces}</volume></mesh></object></amf>', encoding='ascii')

    vertices = ''.join(f'<vertex x="{x}" y="{y}" z="{z}"/>' for x, y, z in POINTS)
    faces = ''.join(f'<triangle v1="{a}" v2="{b}" v3="{c}"/>' for a, b, c in FACES)
    # ZipInfo fixes the timestamp instead of using the current clock.
    with ZipFile(root / 'solid.3mf', 'w') as archive:
        archive.writestr(ZipInfo('[Content_Types].xml'),
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/></Types>')
        archive.writestr(ZipInfo('_rels/.rels'),
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="r1" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel" '
            'Target="/3D/solid.model"/></Relationships>')
        archive.writestr(ZipInfo('3D/solid.model'),
            '<model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" unit="millimeter" xml:lang="en">'
            f'<resources><object id="1" type="model"><mesh><vertices>{vertices}</vertices>'
            f'<triangles>{faces}</triangles></mesh></object></resources><build><item objectid="1"/></build></model>')


def gltf(root):
    data = b''.join(struct.pack('<3f', *POINTS[i]) for face in FACES for i in face)
    model = {
        'asset': {'version': '2.0'}, 'scene': 0, 'scenes': [{'nodes': [0]}], 'nodes': [{'mesh': 0}],
        'meshes': [{'primitives': [{'attributes': {'POSITION': 0}}]}],
        'accessors': [{'bufferView': 0, 'componentType': 5126, 'count': 12, 'type': 'VEC3',
                       'min': [0, 0, 0], 'max': [8, 6, 4]}],
        'bufferViews': [{'buffer': 0, 'byteLength': len(data)}],
        'buffers': [{'byteLength': len(data)}],
    }
    doc = json.dumps(model).encode('ascii')
    doc += b' ' * (-len(doc) % 4)
    chunks = struct.pack('<I4s', len(doc), b'JSON') + doc + struct.pack('<I4s', len(data), b'BIN\0') + data
    (root / 'solid.glb').write_bytes(struct.pack('<4sII', b'glTF', 2, 12 + len(chunks)) + chunks)
    model['buffers'][0]['uri'] = 'positions.bin'
    (root / 'positions.bin').write_bytes(data)
    (root / 'solid.gltf').write_text(json.dumps(model), encoding='ascii')


def interchange(root):
    coords = [str(x) for point in POINTS for x in point]
    indices = [str(i) for face in FACES for i in face]
    (root / 'solid.dae').write_text(f'''<COLLADA version="1.4.1">
<asset><unit meter="0.01"/><up_axis>Y_UP</up_axis></asset>
<library_geometries><geometry id="solid"><mesh>
<source id="pos"><float_array id="xyz" count="12">{' '.join(coords)}</float_array>
<technique_common><accessor source="#xyz" count="4" stride="3"/></technique_common></source>
<vertices id="v"><input semantic="POSITION" source="#pos"/></vertices>
<triangles count="4"><input semantic="VERTEX" source="#v"/><p>{' '.join(indices)}</p></triangles>
</mesh></geometry></library_geometries></COLLADA>
''', encoding='ascii')
    # FBX complements the final vertex index of each polygon.
    polygons = ','.join(f'{a},{b},{~c}' for a, b, c in FACES)
    (root / 'solid.fbx').write_text(f'''; FBX 7.4.0 project file
Objects: {{
  Geometry: 1, "Geometry::Solid", "Mesh" {{
    Vertices: *12 {{ a: {','.join(coords)} }}
    PolygonVertexIndex: *12 {{ a: {polygons} }}
  }}
}}
''', encoding='ascii')
    (root / 'solid.usda').write_text(f'''#usda 1.0
(
    metersPerUnit = 0.001
    upAxis = "Z"
)
def Mesh "Solid" {{
    point3f[] points = [{', '.join(map(str, POINTS))}]
    int[] faceVertexCounts = [3, 3, 3, 3]
    int[] faceVertexIndices = [{', '.join(indices)}]
    uniform token subdivisionScheme = "none"
}}
''', encoding='ascii')


def rhino():
    def chunk(code, data):
        return struct.pack('<II', code, len(data)) + data

    # Version 4 properties table: 1x2 bottom-up BGR bitmap, padded to four bytes per row.
    dib = struct.pack('<IiiHHII16x', 40, 1, 2, 1, 24, 0, 8) + b'\xff\0\0\0\0\0\xff\0'
    image = chunk(0x20008023, dib + struct.pack('<I', zlib.crc32(dib)))
    prefix = (b'3D Geometry File Format        4' + chunk(1, b'\x1a\0') +
            chunk(0x10000014, image + chunk(0xffffffff, b'')))
    return prefix + chunk(0x7fff, struct.pack('<I', len(prefix) + 12))


def run(binary: Path, root: Path, preview):
    binary, root = binary.resolve(), root.resolve()
    inputs = root / 'fixtures'
    inputs.mkdir()
    body = ''.join(f'{x} {y} {z}\n' for x, y, z in POINTS) + ''.join(f'3 {a} {b} {c}\n' for a, b, c in FACES)
    (inputs / 'solid.off').write_text('OFF\n4 4 6\n' + body, encoding='ascii')
    (inputs / 'solid.ply').write_text(
        'ply\nformat ascii 1.0\nelement vertex 4\nproperty float x\nproperty float y\nproperty float z\n'
        'element face 4\nproperty list uchar int vertex_indices\nend_header\n' + body, encoding='ascii')
    (inputs / 'panel.iges').write_text(iges(), encoding='ascii')
    (inputs / 'solid.dxf').write_text(dxf(), encoding='ascii')
    manufacturing(inputs)
    gltf(inputs)
    interchange(inputs)

    def invoke(*args):
        return json.loads(subprocess.check_output([binary, 'modeling', *args], cwd=root, timeout=30))

    for source in sorted(inputs.iterdir()):
        ext = source.suffix[1:]
        if ext == 'bin':
            continue
        report = invoke('inspect', source)
        mesh = report['mesh']
        fmt = {'glb': 'gltf', 'usda': 'usd'}.get(ext, ext)
        units = {'iges': 'mm', 'gltf': 'm', 'dae': 'm', 'usd': 'm'}.get(fmt)
        extent = {
            'gltf': [8, 4, 6],  # Y-up to Z-up
            'dae': [0.08, 0.04, 0.06],
            'usd': [0.008, 0.006, 0.004],
        }.get(fmt, [8, 6, 4])
        if (report['format'] != fmt or report['units'] != units or
                mesh['extent'] != extent or report['skipped_faces']):
            raise ValueError(f'{source.name}: expected {fmt} {units} {extent}, got {report}')
        if not mesh['triangles'] or (ext != 'iges' and mesh['triangles'] != 4):
            raise ValueError(f'{source.name}: unexpected triangle count: {mesh["triangles"]}')
        output = root / (source.name + '.ppm')
        render = invoke('render', source, output)
        size, _ = preview(output)
        if size != (render['width'], render['height']) or render['skipped_faces']:
            raise ValueError(f'{source.name}: invalid preview: {render}')
        print(f'{source.name}: {fmt} {extent}, {mesh["triangles"]} triangles, quad OK')

    # A saved Rhino thumbnail is not a mesh or a four-view render.
    archive = root / 'thumbnail.3dm'
    archive.write_bytes(rhino())
    output = root / 'thumbnail.ppm'
    render = invoke('render', archive, output)
    if (render['width'], render['height']) != (1, 2) or output.read_bytes() != b'P6\n1 2\n255\n\xff\0\0\0\0\xff':
        raise ValueError(f'{archive.name}: expected red over blue, got {render}')
    result = subprocess.run([binary, 'modeling', 'inspect', archive], cwd=root, capture_output=True, timeout=30)
    if result.returncode != 1 or result.stdout or b'UnsupportedCad' not in result.stderr:
        raise ValueError(f'{archive.name}: expected unsupported geometry, got {result}')
    print(f'{archive.name}: embedded thumbnail OK, geometry inspection rejected')
