"""Exercise animation, revision evidence and native job -> asset interoperability."""
import json
from pathlib import Path
import subprocess


def moving_arm():
    return {
        'meta': {'format_version': '5.0', 'model_format': 'free'},
        'elements': [
            {'uuid': 'a', 'name': 'tip', 'from': [0, 0, 0], 'to': [1, 1, 1]},
            {'uuid': 'b', 'name': 'base', 'from': [3, 0, 0], 'to': [4, 1, 1]},
        ],
        'groups': [{'uuid': 'g', 'name': 'arm', 'origin': [0, 0, 0]}],
        'outliner': [{'uuid': 'g', 'children': ['a']}, 'b'],
        'animations': [{'name': 'wave', 'length': 2, 'loop': 'loop', 'animators': {
            'g': {'keyframes': [
                {'channel': 'position', 'time': t, 'data_points': [{'y': t}]}
                for t in (0, 2)
            ]}
        }}],
    }


def run(binary: Path, root: Path):
    def call(*args, reject=False):
        p = subprocess.run([binary, 'modeling', *args], capture_output=True, text=True, timeout=30)
        if bool(p.returncode) != reject or 'panic' in p.stderr or 'leaked' in p.stderr:
            raise ValueError(f'{args}: status {p.returncode}: {p.stderr}')
        return {} if reject else json.loads(p.stdout)

    project = root / 'moving arm.bbmodel'
    project.write_text(json.dumps(moving_arm()))
    tree = call('tree', project)
    assert tree['clips'] == [{'name': 'wave', 'seconds': 2, 'looping': True}]
    assert any(n['name'] == 'tip' and n['parent'] == 'g' for n in tree['nodes'])
    assert call('inspect', project, '--select', 'arm')['mesh']['triangles'] == 12
    call('inspect', project, '--select', 'no such node', reject=True)
    call('render', project, root / 'no.ppm', '--texture', 'missing.png', reject=True)
    call('render', project, root / 'bad.ppm', '--clip', 'absent', reject=True)
    poses = []
    for t in (0, 1, 2):
        flags = ['--clip', 'wave', '--time', str(t)]
        dims = call('inspect', project, *flags)['mesh']['extent']
        assert dims == [4, 1, 1 + (t % 2)], dims
        output = root / f'frame{t}.ppm'
        call('render', project, output, *flags, '--view', 'front')
        poses.append(output.read_bytes())
    assert poses[0] == poses[2] != poses[1]
    print('Blockbench: hierarchy, subtree isolation, numeric interpolation and looping OK')

    spacer = root / 'inputs' / 'ring.step'
    sheets = []
    for name, flags in [('dimensions', []), ('section', ['z', '3'])]:
        output = root / f'{name}.ppm'
        call(name, spacer, *flags, output)
        raw = output.read_bytes().split(b'\n', 3)[3]
        assert len(set(raw)) > 3, f'blank {name}'
        sheets.append(raw)
    assert sheets[0] != sheets[1]
    call('section', spacer, 'x', '40', root / 'miss.ppm', reject=True)
    overlay = root / 'changes.ppm'
    report = call('diff', spacer, root / 'thicker.step', overlay)
    assert min(report[k] for k in ('added', 'removed', 'unchanged')) > 0, report
    raw = overlay.read_bytes().split(b'\n', 3)[3]
    assert any(r > 2*g for r, g in zip(raw[::3], raw[1::3]))
    assert any(g > 2*r for r, g in zip(raw[::3], raw[1::3]))
    print('Ring: dimension sheet, section hit/miss and red/green revision overlay OK')

    job = Path(__file__).resolve().parents[2] / 'examples' / 'scene3d' / 'orrery.json'
    out = root / 'scene-output'
    result = call('build', job, out)
    assert result == json.loads((out / 'result.json').read_text())
    assert (out / 'noon.png').read_bytes() != (out / 'midnight.png').read_bytes()
    model = out / 'orrery.gltf'
    assert call('inspect', model)['mesh']['triangles'] > 0
    call('render', model, root / 'native.ppm')
    call('build', job, out, reject=True)
    print('scene3d: job, two frames, glTF export, reimport, quad and overwrite protection OK')
