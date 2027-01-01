"""Compare scene3d PNG silhouettes with live Blender Cycles coverage."""
import argparse
from pathlib import Path
import subprocess
import tempfile

from workflow import check, png, run


OPERATIONS = [
    dict(op='cube', id='a', size=1.5),
    dict(op='transform', id='a', location=[.1, -1, .3], rotation=[.28, -.37, .52],
         scale=[1.15, .85, 1.25]),
    dict(op='material', id='a', color=[255, 0, 0]),
    dict(op='sphere', id='b', radius=.98, segments=48, rings=24),
    dict(op='transform', id='b', location=[.1, 1, -.15]),
    dict(op='material', id='b', color=[0, 255, 0]),
]
CAMERA = dict(width=128, height=128, eye=[4, -6, 4], target=[.18, -.1, .25],
              ortho_scale=5.5, fov=37, background=[0, 0, 255])
RENDERS = [dict(file=file, ids=['a', 'b'], options=dict(CAMERA, projection=projection))
           for projection, file in [('orthographic', 'render.png'), ('perspective', 'perspective.png')]]
SIZE = CAMERA['width']


def mask(path, label):
    pixels = png(path)
    stride = len(pixels) // (SIZE * SIZE)
    if label == 'alpha':
        check(stride == 4, f'{path}: missing Blender alpha')
        return {i for i, alpha in enumerate(pixels[3::stride]) if alpha >= 128}
    # The blue background and green sphere remain distinguishable under flat shading.
    if label == 'all':
        return {i for i, blue in enumerate(pixels[2::stride]) if blue == 0}
    return {i for i, green in enumerate(pixels[1::stride]) if green > 0}


def iou(a, b):
    return len(a & b) / max(1, len(a | b))


def compare(root, render, label):
    name = render['file']
    actual = mask(root / 'cli' / name, label)
    reference = mask(root / f'{label}-{name}', 'alpha')
    # Cycles samples subpixels; scene3d tests pixel centers. Allow edge noise,
    # but reject a four-pixel horizontal registration error as a negative control.
    shifted = {i + 4 for i in actual if i % SIZE < SIZE - 4}
    score, control = iou(actual, reference), iou(shifted, reference)
    report = f"{render['options']['projection']} {label}: IoU {score:.4f}, shifted {control:.4f}"
    if not control < .96 <= score:
        out = Path(tempfile.mkdtemp(prefix='scene3d-mismatch-'))
        for key, points in [('cli', actual), ('blender', reference), ('shifted', shifted)]:
            raster = bytes(255 if i in points else 0 for i in range(SIZE * SIZE))
            (out / f'{key}.pgm').write_bytes(f'P5\n{SIZE} {SIZE}\n255\n'.encode() + raster)
        raise AssertionError(f'{report}; expected shifted < .96 <= IoU; masks in {out}')
    print(report)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('exe', type=Path)
    args = parser.parse_args()
    adapter = Path(__file__).resolve().parent / 'oracle' / 'silhouette.py'
    with tempfile.TemporaryDirectory(prefix='scene3d-') as directory:
        root = Path(directory)
        (root / 'cases').mkdir()
        run(args.exe.resolve(), root, 'cli', OPERATIONS, [], renders=RENDERS)
        result = subprocess.run(['blender', '--background', '--factory-startup', '--disable-autoexec',
                                 '--offline-mode', '--python-exit-code', '1', '--python', adapter,
                                 '--', root / 'cases' / 'cli.json', root], cwd=root, timeout=90,
                                capture_output=True, text=True)
        check(result.returncode == 0, result.stdout + result.stderr)
        for render in RENDERS:
            for label in ('all', 'visible'):
                compare(root, render, label)


if __name__ == '__main__':
    main()
