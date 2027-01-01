"""Live Blender -> scene3d -> Blender PLY interchange via public operators."""
from pathlib import Path
import subprocess
import sys
import tempfile


CASES = ('points', 'ascii', 'binary')
POSITIONS = [(0, 0, 1), (2, 0, 1), (2, 3, 1), (0, 3, 1)]
COLORS = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0)]
UVS = [(0, 0), (1, 0), (1, .5), (0, .5)]


def fixture(action):
    import bpy

    for name in CASES:
        bpy.ops.wm.read_factory_settings(use_empty=True)
        faces = [] if name == 'points' else [(0, 1, 2, 3)]
        if action == 'create':
            data = bpy.data.meshes.new(name)
            data.from_pydata(POSITIONS, [], faces)
            obj = bpy.data.objects.new(name, data)
            bpy.context.collection.objects.link(obj)
            bpy.context.view_layer.objects.active = obj
            colors = data.color_attributes.new(name='Color', type='FLOAT_COLOR', domain='POINT')
            for item, rgb in zip(colors.data, COLORS):
                item.color = (*rgb, 1)
            if faces:
                for item, uv in zip(data.uv_layers.new().data, UVS):
                    item.uv = uv
            path = Path(name + '.ply').resolve()
            assert bpy.ops.wm.ply_export(filepath=str(path), ascii_format=name == 'ascii',
                                         export_uv=bool(faces), export_colors='LINEAR',
                                         export_normals=True) == {'FINISHED'}
        else:
            path = Path(name, 'copy.ply').resolve()
            assert bpy.ops.wm.ply_import(filepath=str(path), import_colors='LINEAR') == {'FINISHED'}
            data = bpy.context.object.data
            assert [tuple(v.co) for v in data.vertices] == POSITIONS, name
            assert [tuple(f.vertices) for f in data.polygons] == faces, name
            colors = data.color_attributes.active_color
            assert colors and colors.domain == 'POINT', name
            assert [tuple(c.color[:3]) for c in colors.data] == COLORS, name
            if faces:
                assert [tuple(item.uv) for item in data.uv_layers.active.data] == UVS, name


def main(exe, root):
    from workflow import run

    def blender(action):
        subprocess.run(['blender', '-b', '--factory-startup', '--disable-autoexec', '--offline-mode',
                        '--python-exit-code', '1', '--python', Path(__file__).resolve(),
                        '--', action], cwd=root, check=True, timeout=90)

    blender('create')
    for name in CASES:
        load = dict(op='import', id='model', file=name + '.ply')
        run(exe, root, name, [load], [], source=root, exports=[dict(file='copy.ply')])
        assert (root / name / 'copy.ply').read_bytes().startswith(b'ply\nformat binary_little_endian 1.0\n')
    blender('verify')
    print('Blender PLY round trips: ok')


if __name__ == '__main__':
    if '--' in sys.argv:
        fixture(sys.argv[-1])
    else:
        with tempfile.TemporaryDirectory() as tmp:
            main(Path(sys.argv[1]).resolve(), Path(tmp))
