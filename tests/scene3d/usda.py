"""Compare a folded tile with a UV seam in each direction, using Blender 5.0.1."""
from pathlib import Path
import subprocess
import sys
import tempfile


VERTICES = [[0, 0, 0], [2, 0, 0], [3, 2, 0], [1, 3, 0], [-1, 2, 0], [1, -1, 2]]
FACES = [[0, 1, 2, 3, 4], [1, 0, 5]]
UVS = [[0, 0], [.5, 0], [1, .5], [.5, 1], [0, .5], [1, 0], [.75, 0], [.75, .75]]


def blender():
    import bpy

    assert bpy.app.version == (5, 0, 1)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    assert bpy.ops.wm.usd_import(filepath=str(Path('write/tile.usda').resolve())) == {'FINISHED'}
    obj, = [o for o in bpy.context.scene.objects if o.type == 'MESH']
    assert [list(obj.matrix_world @ v.co) for v in obj.data.vertices] == VERTICES
    assert [list(p.vertices) for p in obj.data.polygons] == FACES
    assert [list(v.uv) for v in obj.data.uv_layers.active.data] == UVS

    # Build a new mesh, not a re-export of the imported stage.
    bpy.ops.wm.read_factory_settings(use_empty=True)
    tile = bpy.data.meshes.new('FoldedTile')
    tile.from_pydata(VERTICES, [], FACES)
    layer = tile.uv_layers.new(name='UVMap')
    for corner, uv in zip(layer.data, UVS):
        corner.uv = uv
    bpy.context.collection.objects.link(bpy.data.objects.new('Tile', tile))
    assert bpy.ops.wm.usd_export(filepath=str(Path('source.usda').resolve()),
                                 export_materials=False) == {'FINISHED'}


def main(exe, root):
    from workflow import close, inspect, run

    run(exe, root, 'write', [dict(op='mesh', id='tile', vertices=VERTICES, faces=FACES, uvs=UVS)],
        [], source=root, exports=[dict(file='tile.usda')])
    subprocess.run(['blender', '-b', '--factory-startup', '--disable-autoexec', '--offline-mode',
                    '--python-exit-code', '1', '--python', Path(__file__).resolve(), '--'],
                   cwd=root, check=True, timeout=90)
    row, = run(exe, root, 'read', [dict(op='import', id='x', file='source.usda')],
               [inspect('x', 1, 'mesh', 'uvs')], source=root)
    close(row['mesh']['vertices'], VERTICES, 'positions')
    assert row['mesh']['faces'] == FACES
    close(row['uvs'], UVS, 'UVs')
    print('USDA: both directions match Blender 5.0.1')


if __name__ == '__main__':
    if '--' in sys.argv:
        blender()
    else:
        with tempfile.TemporaryDirectory() as tmp:
            main(Path(sys.argv[1]).resolve(), Path(tmp))
