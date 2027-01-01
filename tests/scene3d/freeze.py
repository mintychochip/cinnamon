"""Stage fresh references for review, never update the checked-in corpus."""
import json
from pathlib import Path
import tempfile

from suite import BASE, ROOT, compare, compare_case, digest, live, load


def stage_profile(stage, name):
    from profiles import blender
    from linked import check as linked_check
    from mesh_edits import check as edits_check

    case = BASE / 'profiles' / (name + '.json')
    script = name + '.py'
    with tempfile.TemporaryDirectory(dir=stage) as tmp:
        paths = [Path(tmp) / filename for filename in ('first.json', 'second.json')]
        for path in paths:
            blender(script, case, path)
        first, second = map(load, paths)
    a, b = first.pop('artifact'), second.pop('artifact')
    pin = load(BASE / 'frozen/identity.json')['manifest']
    if first != second or any(first[key] != pin[key] for key in ('blender', 'build')):
        raise ValueError(f'{name}: unstable or unpinned reference')
    if name == 'linked':
        linked_check(a, b)
    elif name == 'mesh_edits':
        edits_check(a, b)
    elif name in ('edit_layers', 'edit_select', 'edit_region', 'edit_rinset', 'edit_bevel'):
        # Blender emits these faces in different orders across processes.
        from profiles import edit_layers_rows
        for ref, got in edit_layers_rows(a, b):
            if diff := compare(ref, got):
                raise ValueError(f'{name}: unstable reference: {diff}')
    elif diff := compare_case(name, a, b):
        raise ValueError(f'{name}: unstable reference: {diff}')
    first.update(case_sha256=digest(case), adapter_sha256=digest(BASE / 'oracle' / script))
    dest = stage / 'profiles' / case.name
    dest.parent.mkdir(exist_ok=True)
    dest.write_text(json.dumps(dict(manifest=first, artifact=a), indent=2, allow_nan=False) + '\n')


def main():
    root = ROOT / 'zig-out' / 'scene3d'
    root.mkdir(parents=True, exist_ok=True)
    stage = Path(tempfile.mkdtemp(dir=root, prefix='references-'))
    for case in sorted((BASE / 'cases').glob('*.json')):
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            a, manifest = live(case, Path(tmp) / 'a')
            b, other = live(case, Path(tmp) / 'b')
            diff = compare_case(case.stem, a, b)
            if manifest != other or diff:
                raise ValueError(f'{case.name}: unstable reference: {diff or "manifest"}')
            # Blender can emit equivalent polygon loops in different orders.
            # Leave raw dumps alone for the cases with an index-order contract.
            if case.stem in ('edits', 'modifiers', 'primitives'):
                for result in a['results']:
                    faces = result['mesh']['faces']
                    for i, f in enumerate(faces):
                        k = f.index(min(f))
                        faces[i] = f[k:] + f[:k]
                    faces.sort()
            payload = {'manifest': manifest, 'artifact': a}
            (stage / case.name).write_text(json.dumps(payload, indent=2, allow_nan=False) + '\n')
    for name in ('constraints', 'linked', 'mesh_edits', 'triangulate', 'ngon', 'edit_layers', 'edit_select', 'edit_region', 'edit_rinset', 'edit_bevel', 'surfaces'):
        stage_profile(stage, name)
    print(stage)


if __name__ == '__main__':
    main()
