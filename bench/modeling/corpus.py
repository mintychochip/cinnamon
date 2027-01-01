"""Offline smoke checks for trusted local models; not a sandbox or fidelity test.

Example: python3 bench/modeling/corpus.py --binary zig-out/bin/cinnamon \
    --clips --roundtrip ./fixtures

IDs are 1-based in argument order, then sorted depth-first directory order.
Only staged files are available as dependencies: specify the containing directory
or list sidecars alongside explicit files. No filenames, model data, diagnostics
or pictures are included in the report. Keep inputs stationary during the run.
"""

import argparse
import json
import math
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile


MODELS = set('step stp iges igs stl obj ply off amf 3mf dxf gltf glb bbmodel '
             'json vox fbx dae usd usda usdc usdz 3dm'.split())
SIDECARS = set('bin mtl png jpg jpeg bmp gif'.split())
MAX_ENTRIES = 4096
MAX_BYTES = 64 << 20
MAX_TOTAL = 512 << 20


class Failure(Exception):
    """Fixed reason codes only; never include CLI output or paths."""


def local(path):
    path = Path(path)
    if not path.is_absolute():
        path = Path.cwd() / path
    for part in (*reversed(path.parents), path):
        if part.is_symlink():
            raise Failure('symlink')
    return path.resolve(strict=True)


def discover(paths, limit, depth):
    files = []
    seen = set()
    entries = models = total = 0

    def visit(path, remaining):
        nonlocal entries, models, total
        info = path.lstat()
        if stat.S_ISDIR(info.st_mode):
            children = []
            with os.scandir(path) as listing:
                for child in listing:
                    entries += 1
                    if entries > MAX_ENTRIES:
                        raise Failure('entry_limit')
                    children.append(Path(child.path))
            for child in sorted(children):
                if child.is_symlink() or (not remaining and child.is_dir()):
                    continue
                visit(child, remaining - 1)
        elif stat.S_ISREG(info.st_mode):
            ext = path.suffix.lower()[1:]
            if ext not in MODELS | SIDECARS or path in seen:
                return
            seen.add(path)
            if ext in MODELS:
                models += 1
                if models > limit:
                    raise Failure('model_limit')
            total += info.st_size
            if total > MAX_TOTAL or info.st_size > MAX_BYTES:
                raise Failure('size_limit')
            files.append((path, ext))

    for path in paths:
        if not path.is_dir() and (not path.is_file() or path.suffix.lower()[1:] not in MODELS | SIDECARS):
            raise Failure('unsupported_input')
        visit(path, depth)
    if not models:
        raise Failure('no_models')
    return files


def stage(files, root):
    # Preserve relative paths, including explicitly named adjacent sidecars.
    base = Path(os.path.commonpath([p.parent for p, _ in files]))
    for path, _ in files:
        target = root / path.relative_to(base)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target, follow_symlinks=False)
        if target.is_symlink():
            raise Failure('symlink')
    return [(root / p.relative_to(base), ext) for p, ext in files if ext in MODELS]


def invoke(binary, work, timeout, *args):
    proc = subprocess.run([binary, 'modeling', *args], cwd=work, timeout=timeout,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if proc.returncode:
        raise Failure('crash' if proc.returncode < 0 else 'cli_error')
    # Export may intentionally write only the destination, without JSON.
    if args[0] == 'export':
        return None
    result = json.loads(proc.stdout)
    if not isinstance(result, dict):
        raise Failure('invalid_report')
    return result


def geometry(report):
    mesh = report['mesh']
    if report['skipped_faces']:
        raise Failure('skipped_faces')
    if not (mesh['triangles'] > 0 or mesh['lines'] > 0):
        raise Failure('empty_mesh')
    return mesh['triangles']


def verify(args, path, work, checks):
    def call(action, *values):
        return invoke(args.binary, work, args.timeout, action, *values)

    def render(source, *pose):
        output = work / 'view.ppm'
        report = call('render', source, output, *pose)
        w, h = report['width'], report['height']
        header = f'P6\n{w} {h}\n255\n'.encode('ascii')
        data = output.read_bytes()
        output.unlink()
        pixels = data[len(header):]
        if not data.startswith(header) or len(pixels) != 3 * w * h or report['skipped_faces']:
            raise Failure('invalid_frame')
        if pixels == pixels[:3] * (w * h):
            raise Failure('blank_frame')

    checks['inspect'] = 'running'
    report = call('inspect', path)
    original = geometry(report)
    checks['inspect'] = 'pass'
    checks['render'] = 'running'
    render(path)
    checks['render'] = 'pass'
    if args.tree or args.clips:
        checks['tree'] = 'running'
        tree = call('tree', path)
        if (not isinstance(tree['nodes'], list) or not isinstance(tree['clips'], list)
                or len(tree['nodes']) != report['objects'] or len(tree['clips']) != report['animations']):
            raise Failure('tree_mismatch')
        checks['tree'] = 'pass'
        if args.clips:
            checks['clips'] = 'not_applicable'
            for clip in tree['clips'][:args.clips]:
                checks['clips'] = 'running'
                duration = clip['seconds']
                if not math.isfinite(duration) or duration < 0:
                    raise Failure('invalid_duration')
                # Exclude the endpoint, which wraps to frame zero for looping clips.
                for i in range(args.frames):
                    pose = ('--clip', clip['name'], '--time', str(duration * i / args.frames))
                    geometry(call('inspect', path, *pose))
                    render(path, *pose)
                checks['clips'] = 'pass'
    if args.roundtrip:
        # Preview exports flatten triangles only, never wireframe lines.
        if not original:
            checks['roundtrip'] = 'not_applicable'
            return
        checks['roundtrip'] = 'running'
        output = work / ('export.' + args.format)
        call('export', path, output)
        if geometry(call('inspect', output)) != original:
            raise Failure('triangle_count_changed')
        render(output)
        checks['roundtrip'] = 'pass'


def run(args):
    args.binary = local(args.binary)
    if not args.binary.is_file() or not os.access(args.binary, os.X_OK):
        raise Failure('invalid_binary')
    paths = [local(p) for p in args.paths]
    files = discover(paths, args.limit, args.depth)
    # gettempdir() would probe writability before we can exclude input trees.
    temp = Path(os.environ.get('TMPDIR') or '/tmp').resolve(strict=True)
    if any(p == temp or p in temp.parents for p in paths):
        raise Failure('temp_inside_input')
    results = []
    with tempfile.TemporaryDirectory(dir=temp) as tmp:
        inputs = stage(files, Path(tmp) / 'inputs')
        for index, (path, ext) in enumerate(inputs, 1):
            work = Path(tmp) / str(index)
            work.mkdir()
            checks = {}
            row = dict(id=index, type=ext, checks=checks, passed=False)
            try:
                verify(args, path, work, checks)
                row['passed'] = True
            except Failure as e:
                row['error'] = str(e)
            except subprocess.TimeoutExpired:
                row['error'] = 'timeout'
            except OSError:
                row['error'] = 'io_error'
            except (KeyError, TypeError, ValueError, OverflowError, RecursionError):
                row['error'] = 'invalid_report'
            if not row['passed']:
                checks[next(reversed(checks))] = 'fail'
            results.append(row)
            shutil.rmtree(work)
    return dict(passed=all(row['passed'] for row in results), results=results)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--binary', required=True, help='local Cinnamon executable')
    parser.add_argument('--limit', type=int, default=64, help='reject over this many models (default 64)')
    parser.add_argument('--depth', type=int, default=4, help='nested directories to visit (default 4)')
    parser.add_argument('--timeout', type=int, default=30, help='seconds per invocation (default 30)')
    parser.add_argument('--tree', action='store_true', help='check node and clip enumeration')
    parser.add_argument('--clips', action='store_const', const=1, default=0,
                        help='also inspect and render samples of the first clip, if present')
    parser.add_argument('--frames', type=int, default=3, help='samples per clip (default 3)')
    parser.add_argument('--roundtrip', action='store_true', help='export, re-inspect triangle counts and render')
    parser.add_argument('--format', choices=['obj', 'glb', 'gltf', 'stl', 'usda'], default='obj')
    parser.add_argument('paths', nargs='+', help='files or directories; no default search')
    args = parser.parse_args()
    if not (1 <= args.limit <= 1024 and 0 <= args.depth <= 16 and 1 <= args.frames <= 16
            and 1 <= args.timeout <= 600):
        parser.error('expected limit 1..1024, depth 0..16, frames 1..16, timeout 1..600')
    try:
        report = run(args)
    except Failure as e:
        report = dict(passed=False, error=str(e))
    except (OSError, RuntimeError):
        report = dict(passed=False, error='input_or_workspace_error')
    print(json.dumps(report, sort_keys=True))
    return 0 if report['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
