"""Live differential for local duplicates, not external .blend library links."""
import copy
from pathlib import Path
import shlex
import sys
import tempfile

from profiles import blender
from suite import BASE, ROOT, candidate, compare, digest, fail, load, topology


def check(reference, actual):
    left, right = copy.deepcopy(reference), copy.deepcopy(actual)
    for ref, got in zip(left['results'], right['results'], strict=True):
        where = f"linked.{ref['id']}@{ref['frame']}"
        # Unique positions identify vertices; edge order and polygon starts can differ.
        topology(ref.pop('mesh'), got.pop('mesh'), where + '.mesh')
    error = compare(left, right)
    if error:
        fail(error)


def controls(reference):
    for field in ('world_matrix', 'mesh'):
        bad = copy.deepcopy(reference)
        rows = {row['id']: row for row in bad['results']}
        if field == 'world_matrix':
            rows['wings'][field] = rows['row'][field]
        else:
            rows['panel'][field] = rows['detached'][field]
        try:
            check(reference, bad)
        except AssertionError as exc:
            if field not in str(exc):
                raise
        else:
            fail(f'linked: accepted corrupt {field}')


def main(exe):
    folder = ROOT / 'zig-out' / 'scene3d'
    folder.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(dir=folder, prefix='linked-'))
    case = out / 'linked.json'
    case.write_bytes((BASE / 'profiles/linked.json').read_bytes())
    pin = load(BASE / 'frozen/identity.json')['manifest']
    print(f"linked: Blender {pin['blender']} {pin['build']} case={digest(case)} native={digest(exe)}\n"
          f"artifacts: {out}\nreplay: {shlex.join([sys.executable, *sys.argv])}")
    actual = candidate(exe, case, out / 'native')
    captures = []
    for i in range(2):
        path = out / f'blender-{i}.json'
        blender('linked.py', case, path)
        capture = load(path)
        if any(capture[key] != pin[key] for key in ('blender', 'build')):
            fail(f"unexpected Blender {capture['blender']} {capture['build']}")
        captures.append(capture['artifact'])
    check(*captures)
    controls(captures[0])
    check(captures[0], actual)
    print('linked: four objects match; wrong parent matrix and stale shared mesh rejected')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
