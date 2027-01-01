"""Check pixel-center raster passes independently of camera projection code in Zig."""
from pathlib import Path
import sys
import tempfile

from profiles import blender
from suite import BASE, ROOT, load
from workflow import check, png, run

OPS = [dict(op='cube', id='a', size=1.8),
       dict(op='transform', id='a', location=[.1, -.6, .3], rotation=[.28, -.37, .52], scale=[1.15, .85, 1.25]),
       dict(op='material', id='a', color=[255, 19, 9]),
       dict(op='cube', id='b', size=2),
       dict(op='transform', id='b', location=[.1, 1, -.15], rotation=[-.4, .23, .61], scale=[.9, 1, .8]),
       dict(op='material', id='b', color=[3, 231, 17])]
CAMERA = dict(width=128, height=128, eye=[4, -6, 4], target=[.18, -.1, .25],
              ortho_scale=5.5, fov=37, depth_range=[5, 12])
# Roundoff at an 8-bit quantization boundary can change a component by one.
LIMITS = dict(mask=0, object_index=0, albedo=0, normal=1, depth=1)
RENDERS = [dict(file=f'{projection}-{key}.png', options=dict(CAMERA, projection=projection, **{'pass': key}))
           for projection in ('orthographic', 'perspective') for key in LIMITS]


def compare(expected, actual):
    return max(abs(a - b) for a, b in zip(expected, actual, strict=True))


def main(exe):
    parent = ROOT / 'zig-out/scene3d'
    parent.mkdir(exist_ok=True, parents=True)
    root = Path(tempfile.mkdtemp(dir=parent, prefix='visibility-'))
    print('visibility artifacts:', root)
    (root / 'cases').mkdir()
    run(exe, root, 'native', OPS, [], renders=RENDERS)
    pin = load(BASE / 'frozen/identity.json')['manifest']
    first, second = root / 'first', root / 'second'
    for folder in (first, second):
        folder.mkdir()
        blender('visibility.py', root / 'cases/native.json', folder)
        metadata = load(folder / 'build.json')
        check(all(metadata[k] == pin[k] for k in ('blender', 'build')), 'wrong visibility build')
    for request in RENDERS:
        name = request['file']
        key = request['options']['pass']
        raw = Path(name).with_suffix('.rgb')
        expected = (first / raw).read_bytes()
        repeat = (second / raw).read_bytes()
        actual = png(root / 'native' / name)
        heat = bytes(abs(a-b) for a, b in zip(expected, actual, strict=True))
        (root / (raw.stem + '.ppm')).write_bytes(b'P6\n128 128\n255\n' + heat)
        # A one-pixel camera offset must trip every pass, including object labels.
        shifted = expected[3:] + expected[:3]
        noise, control = compare(expected, repeat), compare(expected, shifted)
        print(f'{name}: max byte error {max(heat)}, reference variation {noise}, shifted {control}')
        check(max(noise, max(heat)) <= LIMITS[key] < control, f'{name}: pass or negative control failed')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
