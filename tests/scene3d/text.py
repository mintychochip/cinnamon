"""Exercise the text operation with a local TrueType font (e.g. Liberation Sans)."""
from collections import Counter
import json
import math
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def check(exe, font, folder):
    target = folder / 'Test.ttf'
    shutil.copyfile(font, target)

    def run(text, reject=False, **options):
        op = dict(op='text', id='title', file=target.name, text=text, **options)
        job = dict(version=1, operations=[op], inspect=[dict(id='title', outputs=['mesh'])])
        case = folder / 'input.json'
        case.write_text(json.dumps(job))
        out = Path(tempfile.mkdtemp(dir=folder))
        proc = subprocess.run([exe, 'run', case, '--out', out], capture_output=True,
                              text=True, timeout=30)
        if reject:
            assert proc.returncode == 1 and json.loads(proc.stderr)['error'], proc.stderr
            return
        assert proc.returncode == 0, proc.stderr
        return json.loads((out / 'result.json').read_text())['results'][0]['mesh']

    ring = run('O', size=2, extrude=0.25)
    vertices = ring['vertices']
    assert {v[2] for v in vertices} == {0, 0.25}
    edges = Counter((a, b) for f in ring['faces'] for a, b in zip(f, f[1:] + f[:1]))
    assert all(n == edges[b, a] == 1 for (a, b), n in edges.items())
    # A closed extrusion of a single ring has Euler characteristic zero.
    assert len(vertices) - len(edges) // 2 + len(ring['faces']) == 0
    assert len(run('O', resolution=2)['vertices']) < len(vertices)
    lines = run('O\nO', size=2, line_height=1.5, align='center')['vertices']
    assert len(lines) == 2 * len(vertices)
    for p, q in zip(lines, lines[len(vertices):]):
        assert p[0] == q[0] and math.isclose(p[1] - q[1], 3)
    assert min(v[0] for v in lines) < 0 < max(v[0] for v in lines)
    assert run('A B8', spacing=0.25) == run('A B8', spacing=0.25)
    run('A', reject=True, resolution=33)
    run(' ', reject=True)
    target.write_bytes(target.read_bytes()[:60])
    run('O', reject=True)
    print('text: ring topology, resolution, layout, repeatability and rejection passed')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as tmp:
        check(sys.argv[1], sys.argv[2], Path(tmp))
