"""Replay jobs in an empty Linux filesystem containing only the CLI and input."""
from pathlib import Path
import subprocess
import sys
import tempfile

from suite import BASE, ROOT, candidate, compare, digest, fail, load


def isolated(exe, case, out):
    out.mkdir()
    subprocess.run(['bwrap', '--unshare-all', '--die-with-parent', '--clearenv',
                    '--ro-bind', exe, '/scene3d', '--ro-bind', case, '/job.json',
                    '--bind', out, '/out', '/scene3d', 'run', '/job.json', '--out', '/out'],
                   timeout=180, check=True)
    return load(out / 'result.json')


def main(exe):
    print('isolated candidate sha256:', digest(exe))
    with tempfile.TemporaryDirectory() as tmp:
        for case in [ROOT / 'examples/scene3d/orrery.json', BASE / 'profiles/triangulate.json',
                     BASE / 'profiles/armature.json', BASE / 'profiles/geometry_nodes.json',
                     BASE / 'profiles/cloth.json', BASE / 'profiles/sequence.json']:
            job = load(case)
            folder = Path(tmp) / case.stem
            folder.mkdir()
            actual = isolated(exe, case, folder / 'isolated')
            regular = candidate(exe, case, folder / 'regular')
            diff = compare(regular, actual)
            if diff or len(actual['results']) != len(job['inspect']):
                fail(f'{case}: {diff or "wrong inspection count"}')
            for output in job.get('exports', []) + job.get('renders', []) + job.get('sequences', []):
                file = output['file']
                path = folder / 'isolated' / file
                if not path.stat().st_size or digest(path) != digest(folder / 'regular' / file):
                    fail(f'{case}: inconsistent output {file}')
            print(case.stem + ': isolated replay matches')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
