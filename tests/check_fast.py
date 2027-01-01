#!/usr/bin/env python3
"""m.check --fast runs the likely Python and Go tests, and never calls that a pass.

Each test appends its name to a file outside the repository, so which tests
really ran is observable rather than inferred from the wording. A mocked
local model supplies the scripts; no real model or network service is
involved. The Go half needs a Go toolchain and the goal half needs pexpect,
and each says so when it is skipped.
"""
from http.server import HTTPServer
from pathlib import Path
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from goal_evidence import Chat

NOTE = 'changed and no m.verify has passed since'


class Recorder(Chat):
    def do_POST(self):
        body = self.rfile.read(int(self.headers['Content-Length']))
        self.server.bodies.append(json.loads(body))

        class Again:
            def read(self, n):
                return body
        self.rfile, kept = Again(), self.rfile
        try:
            super().do_POST()
        finally:
            self.rfile = kept


def counted(counter, name, check):
    return ('import pathlib, unittest\n' + check[0] +
            'class T(unittest.TestCase):\n'
            '    def test_it(self):\n'
            f'        p = pathlib.Path({str(counter)!r})\n'
            f"        p.write_text((p.read_text() if p.exists() else '') + {name + chr(10)!r})\n"
            + check[1])


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    with tempfile.TemporaryDirectory() as scratch, \
            HTTPServer(('127.0.0.1', 0), Recorder) as server:
        root = Path(scratch)
        env = dict(HOME=str(root), CINNAMON_CONFIG_DIR=str(root / 'config'),
                   XDG_STATE_HOME=str(root / 'state'), XDG_CACHE_HOME=str(root / 'cache'),
                   XDG_RUNTIME_DIR=str(root), PATH=os.environ['PATH'],
                   GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null',
                   CINNAMON_HARNESS='verify', GOFLAGS='-mod=mod', GOPROXY='off',
                   GOCACHE=str(root / 'gocache'), GOPATH=str(root / 'gopath'),
                   CINNAMON_DECIDER='off', CINNAMON_CLASSIFY='off')

        def git(cwd, *args):
            subprocess.run(['git', '-C', str(cwd), '-c', 'user.name=A',
                            '-c', 'user.email=a@example.com', *args],
                           env=env, check=True, capture_output=True)

        def commit(repo):
            git(repo, 'init', '-q', '-b', 'main')
            git(repo, 'add', '-A')
            git(repo, 'commit', '-qm', 'start')

        threading.Thread(target=server.serve_forever, daemon=True).start()
        server.report = 'Done.'

        def run(script, cwd):
            server.calls, server.bodies, server.script = 0, [], script
            result = subprocess.run(
                [binary, '--base-url', f'http://127.0.0.1:{server.server_port}/v1',
                 '--model', 'mock-1', '-p', 'go'],
                env=env, cwd=cwd, capture_output=True, text=True, timeout=60)
            assert result.returncode == 0, (script, result.stderr)
            assert server.calls == 2, (script, server.calls)
            return str([m['content'] for m in server.bodies[1]['messages']
                        if m['role'] == 'tool'])

        def make_python(name):
            repo, counter = root / name, root / f'{name}-count'
            (repo / 'tests').mkdir(parents=True)
            (repo / '.gitignore').write_text('__pycache__/\n')
            # Seeded, the way any tree tested before has them: a first
            # run that creates bytecode directories changes the tree it
            # ran on, so the check cache quite rightly keeps nothing.
            for cache in (repo / '__pycache__', repo / 'tests/__pycache__'):
                cache.mkdir()
                (cache / 'seed').touch()
            (repo / 'pyproject.toml').write_text('[project]\nname = "x"\nversion = "1"\n')
            (repo / 'calc.py').write_text('VALUE = 1\n')
            (repo / 'report.py').write_text('from calc import VALUE\n\ndef show():\n    return VALUE\n')
            (repo / 'other.py').write_text('VALUE = 2\n')
            (repo / 'tests/test_calc.py').write_text(counted(
                counter, 'calc', ('import calc\n', '        self.assertEqual(calc.VALUE, 1)\n')))
            (repo / 'tests/test_report.py').write_text(counted(
                counter, 'report', ('import report\n', '        self.assertEqual(report.show(), 1)\n')))
            (repo / 'tests/test_other.py').write_text(counted(
                counter, 'other', ('import other\n', '        self.assertEqual(other.VALUE, 2)\n')))
            commit(repo)
            return repo, counter

        try:
            repo, counter = make_python('py')
            # An edit to calc reaches its own test and, through report,
            # report's test too. The unrelated test stays alone, the
            # wording says subset before and after, and the unchecked
            # note is still standing afterwards.
            text = run([('write', {'path': 'calc.py', 'content': 'VALUE = 1  # touched\n'}), ('execute', {'script': 'm.check --fast'})], repo)
            assert counter.read_text().split() == ['calc', 'report'], (counter.read_text(), text)
            assert 'subset only' in text and '2 of 3' in text and 'subset passed' in text, text
            assert 'a full pass' in text, text
            assert NOTE in text, text
            print('ok a changed Python module selects its tests, transitively, and only those')

            # The lane goes through m.verify, so the identical subset
            # comes back from the check cache, still as a subset.
            text = run([('write', {'path': 'calc.py', 'content': 'VALUE = 1  # touched\n'}), ('execute', {'script': 'm.check --fast'})], repo)
            assert counter.read_text().split() == ['calc', 'report'], text
            assert 'cached subset pass' in text and NOTE in text, text
            print('ok an identical subset is cached as a subset')

            # A failing selected test fails the lane.
            text = run([('write', {'path': 'calc.py', 'content': 'VALUE = 99\n'}),
                        ('execute', {'script': "m.check --fast || printf 'lane rc=%s\\n' \"$?\""})], repo)
            assert 'lane rc=1' in text and 'subset failed' in text, text
            assert counter.read_text().split() == ['calc', 'report'] * 2, text
            print('ok a failing selected test fails the lane')

            # pyproject.toml can change every test, so the lane runs the
            # whole suite, says why, and that pass does settle the note.
            (repo / 'calc.py').write_text('VALUE = 1  # touched\n')
            text = run([('write', {'path': 'pyproject.toml', 'content': '[project]\nname = "x"\nversion = "2"\n'}),
                        ('execute', {'script': 'm.check --fast'})], repo)
            assert 'full suite because' in text and 'pyproject.toml' in text, text
            assert counter.read_text().split()[-3:] == ['calc', 'other', 'report'], (counter.read_text(), text)
            assert NOTE not in text, text
            print('ok a build-wide change runs the full suite and says why')

            # A new module no test reaches isn't mappable either. The
            # earlier changes go back to HEAD first, so this change is
            # the only one the lane has to explain.
            (repo / 'calc.py').write_text('VALUE = 1\n')
            (repo / 'pyproject.toml').write_text('[project]\nname = "x"\nversion = "1"\n')
            before = counter.read_text().split()
            text = run([('write', {'path': 'orphan.py', 'content': 'VALUE = 3\n'}),
                        ('execute', {'script': 'm.check --fast'})], repo)
            assert 'full suite because' in text and 'orphan.py' in text, text
            assert sorted(counter.read_text().split()[len(before):]) == ['calc', 'other', 'report'], text
            print('ok an unmappable change runs the full suite')

            # A goal that requires a passing check isn't satisfied by a
            # subset, however confidently the model reports it.
            try:
                import pexpect
            except ImportError:
                print('SKIPPED the goal half: pexpect is not installed')
            else:
                goal_repo, _ = make_python('goal')
                server.calls, server.bodies = 0, []
                server.script = [('write', {'path': 'calc.py', 'content': 'VALUE = 1  # touched\n'}),
                                 ('execute', {'script': 'm.check --fast'})]
                server.report = 'All checks passed.'
                goal_env = {**env, 'TERM': 'xterm-256color'}
                subprocess.run([binary, 'settings', 'trust', 'add'], env=goal_env,
                               cwd=goal_repo, check=True, stdout=subprocess.DEVNULL)
                with pexpect.spawn(binary, ['--base-url',
                                            f'http://127.0.0.1:{server.server_port}/v1',
                                            '--model', 'mock-1'],
                                   env=goal_env, cwd=str(goal_repo), dimensions=(40, 160),
                                   encoding='utf8', timeout=20) as proc:
                    proc.expect_exact('Ask cinnamon')
                    proc.send('/goal --verify Check calc\r')
                    proc.expect_exact('Goal paused: no passing verification')
                    proc.send('/eval\r')
                    proc.expect_exact('check-subset [subset]')
                    proc.send('/exit\r')
                    proc.expect(pexpect.EOF)
                server.report = 'Done.'
                print('ok a subset pass does not satisfy a goal check')

            if not shutil.which('go'):
                print('SKIPPED the Go half: no Go toolchain')
                return
            repo, counter = root / 'go', root / 'go-count'
            (repo / 'go.mod').parent.mkdir(parents=True)
            (repo / 'go.mod').write_text('module example.com/x\n\ngo 1.23\n')
            for pkg, body, want in [
                    ('calc', 'const Value = 1\n', 'Value != 1'),
                    ('report', 'import "example.com/x/calc"\n\nconst Value = calc.Value\n', 'Value != 1'),
                    ('other', 'const Value = 2\n', 'Value != 2')]:
                (repo / pkg).mkdir()
                (repo / pkg / f'{pkg}.go').write_text(f'package {pkg}\n\n{body}')
                (repo / pkg / f'{pkg}_test.go').write_text(
                    f'package {pkg}\n\nimport (\n\t"os"\n\t"testing"\n)\n\n'
                    'func TestIt(t *testing.T) {\n'
                    f'\tf, _ := os.OpenFile({json.dumps(str(counter))}, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0644)\n'
                    f'\tf.WriteString({json.dumps(pkg + chr(10))})\n\tf.Close()\n'
                    f'\tif {want} {{\n\t\tt.Fatal("wrong value")\n\t}}\n}}\n')
            commit(repo)
            text = run([('write', {'path': 'calc/calc.go', 'content': 'package calc\n\nconst Value = 1 // touched\n'}),
                        ('execute', {'script': 'm.check --fast'})], repo)
            assert sorted(counter.read_text().split()) == ['calc', 'report'], (counter.read_text(), text)
            assert 'subset only' in text and '2 of 3' in text and 'subset passed' in text, text
            assert NOTE in text, text
            print('ok a changed Go package selects its packages, transitively, and only those')

            before = counter.read_text().split()
            text = run([('write', {'path': 'go.mod', 'content': 'module example.com/x // touched\n\ngo 1.23\n'}),
                        ('execute', {'script': 'm.check --fast'})], repo)
            assert 'full suite because' in text and 'go.mod' in text, text
            # Go's own cache may spare calc and report. The point is
            # that other, which the lane had left alone, runs now.
            assert 'other' in counter.read_text().split()[len(before):], (counter.read_text(), text)
            assert '$ go test ./...' in text, text
            assert NOTE not in text, text
            print('ok a go.mod change runs the full suite and says why')
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
