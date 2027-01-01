"""Generate synthetic Blender data, patch via scene3d, then reopen in Blender."""
from pathlib import Path
import subprocess
import sys
import tempfile


def fixture(action):
    import bpy

    assert bpy.app.version == (5, 0, 1)
    if action == 'create':
        bpy.ops.wm.read_factory_settings(use_empty=True)
        bpy.ops.mesh.primitive_plane_add(size=4)
        bpy.context.object.data.name = 'Keep'
        bpy.ops.mesh.primitive_cube_add(size=2, calc_uvs=True)
        obj = bpy.context.object
        obj.name = 'TargetObject'
        obj.data.name = 'Target'
        obj['marker'] = 42
        for item in obj.data.uv_layers.active.data:
            item.uv = (0, 0)
        for name, compressed in [('plain', False), ('packed', True)]:
            bpy.ops.wm.save_as_mainfile(filepath=str(Path(f'{name}.blend').resolve()),
                                        compress=compressed)
        for i, item in enumerate(obj.data.uv_layers.active.data):
            item.uv = (i / 32, .5)
        bpy.ops.wm.save_as_mainfile(filepath=str(Path('source.blend').resolve()), compress=True)
    else:
        for path in ('plain/output.blend', 'packed/output.blend'):
            bpy.ops.wm.open_mainfile(filepath=str(Path(path).resolve()), use_scripts=False)
            obj = bpy.data.objects['TargetObject']
            assert obj.data.name == 'Target' and obj['marker'] == 42
            assert sorted(tuple(v.co) for v in obj.data.vertices) == [
                (x, y, z) for x in (3, 7) for y in (-3, -1) for z in (0, 6)]
            assert [tuple(item.uv) for item in obj.data.uv_layers.active.data] == [
                (i / 32, .5) for i in range(24)]
            assert sorted(tuple(v.co) for v in bpy.data.meshes['Keep'].vertices) == [
                (x, y, 0) for x in (-2, 2) for y in (-2, 2)]


def main(exe, root):
    from workflow import run

    def blender(action):
        subprocess.run(['blender', '-b', '--factory-startup', '--disable-autoexec', '--offline-mode',
                        '--python-exit-code', '1', '--python', Path(__file__).resolve(),
                        '--', action], cwd=root, check=True, timeout=90)

    blender('create')
    src = (root / 'source.blend').read_bytes()
    assert src.startswith(b'\x28\xb5\x2f\xfd')
    load = dict(op='import', file='source.blend', id='x', name='Target')
    move = dict(op='transform', id='x', location=[5, -2, 3], scale=[2, 1, 3])
    export = dict(file='output.blend', ids=['x'], template='plain.blend', name='Target')
    for name in ('plain', 'packed'):
        run(exe, root, name, [load, move], [], source=root,
            exports=[dict(export, template=name + '.blend')])
        assert (root / name / 'output.blend').read_bytes().startswith(b'BLENDER17-01v0500')
    blender('verify')
    (root / 'broken.blend').write_bytes(src[:-1])
    run(exe, root, 'truncated', [dict(load, file='broken.blend')], [], source=root, reject=True)
    for label, target in [('topology', 'Keep'), ('missing', 'TargetObject')]:
        run(exe, root, label, [load], [], source=root, reject=True,
            exports=[dict(export, name=target)])
    print('Blender mesh round trip: ok')


if __name__ == '__main__':
    if '--' in sys.argv:
        fixture(sys.argv[-1])
    else:
        with tempfile.TemporaryDirectory() as tmp:
            main(Path(sys.argv[1]).resolve(), Path(tmp))
