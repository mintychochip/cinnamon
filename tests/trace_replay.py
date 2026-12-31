#!/usr/bin/env python3
"""cmn trace list and replay, against made-up logs. No model, no network."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

BINARY = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
T0 = 1_700_000_000_000
ROOT, CHILD, GRANDCHILD = 'a' * 32, 'b' * 32, 'c' * 32
RUN = '1' * 32


class Logs:
    def __init__(self, root):
        self.base = Path(root) / 'state/cinnamon'
        self.cwd = str(Path(root).resolve() / 'project')
        Path(self.cwd).mkdir(parents=True)
        self.env = dict(HOME=root, XDG_STATE_HOME=str(Path(root) / 'state'), PATH=os.environ['PATH'])
        self.seq = {}

    def raw(self, kind, agent, text):
        path = self.base / kind / f'{agent}.jsonl'
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open('a') as f:
            f.write(text)

    def record(self, kind, start, ms, agent, run, task, ok, **more):
        n = self.seq[kind, agent] = self.seq.get((kind, agent), 0) + 1
        record = dict(version=1, started_ms=T0 + start, elapsed_ms=ms, depth=0,
                      id=f'{agent}:{"r" if kind == "requests" else ""}{n}', run_id=run, task_id=task,
                      trigger='user', turn=1, cwd=self.cwd, provider='custom', model='mock-1', ok=ok) | more
        record = {k: v for k, v in record.items() if v is not None}
        self.raw(kind, agent, json.dumps(record) + '\n')
        return record['id']

    def model(self, start, ms, request, agent=ROOT, run=ROOT, task=RUN, ok=True, **more):
        return self.record('requests', start, ms, agent, run, task, ok, request=request, **{'attempt': 1} | more)

    def script(self, start, ms, text, output='', agent=ROOT, run=ROOT, task=RUN, ok=True, **more):
        return self.record('traces', start, ms, agent, run, task, ok, call_id='c', name='execute',
                           arguments=json.dumps({'script': text}), output=output, **more)

    def cmn(self, *args, code=0, cwd=None):
        r = subprocess.run([BINARY, 'trace', *args], env=self.env, cwd=cwd or self.cwd,
                           capture_output=True, text=True, timeout=60)
        assert r.returncode == code, (args, r.returncode, r.stdout, r.stderr)
        return r.stdout if code == 0 else r.stderr

    def json(self, *args):
        return json.loads(self.cmn(*args, '--json'))


def found(report, kind):
    return [f for f in report['findings'] if f['kind'] == kind]


def scenario(test):
    with tempfile.TemporaryDirectory() as root:
        test(Logs(root))
    print('ok', test.__name__.replace('_', ' '))


def timeline_and_totals(t):
    t.model(0, 1000, 1, tokens=dict(input=1000, cache_read=900, output=50), first_content_ms=400)
    parent = t.script(1000, 5000, "m.agent --role scout 'SECRET task'", 'SECRET answer')
    kid = dict(agent=CHILD, depth=1, parent_id=parent)
    t.model(1100, 700, 1, **kid)
    nested = t.script(1800, 3000, "m.agent 'SECRET deeper'", **kid)
    t.model(1900, 500, 1, agent=GRANDCHILD, depth=2, parent_id=nested)
    t.model(6000, 2000, 2)
    text = t.cmn('replay')
    for part in ('Wall 8.0s: model 3.0s (37%), scripts 5.0s (62%), other 0ms',
                 '2 model turns, 1 scripts (0 failed), 2 subagents', '1000 in (90% cached) 50 out',
                 'agent (scout)', 'agent bbbbbbbbbbbb 3.7s: 1 model turns 700ms, 1 scripts 3.0s', 'agent cccccccccccc'):
        assert part in text, (part, text)
    assert 'SECRET' not in text and 'SECRET' not in t.cmn('replay', '--json')
    full = t.cmn('replay', '--full')
    assert "script| m.agent --role scout 'SECRET task'" in full and 'output| SECRET answer' in full
    assert "SECRET deeper" in full and full.count('agent cccccccccccc') == 1
    steps = t.json('replay', '--full')['agents'][0]['steps']
    assert [s['kind'] for s in steps] == ['model', 'script', 'model'] and steps[1]['output'] == 'SECRET answer'
    report = t.json('replay')
    assert (report['wall_ms'], report['model_ms'], report['script_ms'], report['subagent_model_ms']) == (8000, 3000, 5000, 1200)
    assert not report['findings'], report['findings']


def independent_scripts(t):
    t.model(0, 1000, 1)
    t.script(1000, 10, 'cat src/alpha.zig', 'const x = 1;')
    t.model(1010, 2000, 2)
    t.script(3010, 10, 'grep -n widget docs/guide.md', '4:widget')
    t.model(3020, 1500, 3)
    t.script(4520, 10, 'ls bench', 'run.py')
    # Named by the listing before it, then the file just read: both follow.
    t.model(4530, 1000, 4)
    t.script(5530, 10, 'cat bench/run.py', 'print()')
    t.model(5540, 1000, 5)
    t.script(6540, 10, "sed -n '80,90p' bench/run.py", 'x')
    # A command that isn't understood proves nothing either way.
    t.model(6550, 1000, 6)
    t.script(7550, 10, './deploy', 'done')
    # An edit written after a read depended on it.
    t.model(7560, 1000, 7)
    t.script(8560, 10, 'cat other.txt', 'text')
    t.model(8570, 1000, 8)
    t.script(9570, 10, "m.edit third.txt a b", 'edited third.txt at line 1', edited_files=['third.txt'])
    only, = found(t.json('replay'), 'batchable_scripts')
    assert only['steps'] == [2, 4, 6] and only['time_ms'] == 3500 and only['basis'] == 'estimate', only
    assert 'estimate 3.5s    #2 #4 #6 these scripts look independent' in t.cmn('replay')


def repeated_reads(t):
    t.model(0, 1000, 1)
    t.script(1000, 1, 'cat d.zig | head -3', 'x')
    t.script(1001, 9, "sed -n '1,90p' a.zig; cat b.zig; cat c.zig", 'x')
    t.model(1010, 1000, 2)
    t.script(2010, 10, "m.edit b.zig x y", 'edited b.zig at line 1', edited_files=['b.zig'])
    t.model(2020, 1000, 3)
    t.script(3020, 10, "sed -n '5,20p' a.zig", 'x')
    # Edited since, past the first range, or never shown whole.
    for i, text in enumerate(('cat b.zig', "sed -n '80,95p' a.zig", 'cat d.zig')):
        t.model(3030 + i * 1010, 1000, 4 + i)
        t.script(4030 + i * 1010, 10, text, 'x')
    # A checkout can change anything.
    t.model(6060, 1000, 7)
    t.script(7060, 10, 'git checkout main', '')
    t.model(7070, 1000, 8)
    t.script(8070, 10, 'cat c.zig', 'x')
    # And a build is allowed, but said.
    t.model(8080, 1000, 9)
    t.script(9080, 10, 'zig build', '')
    t.model(9090, 1000, 10)
    t.script(10090, 10, 'cat c.zig', 'x')
    first, second = sorted(found(t.json('replay'), 'repeated_read'), key=lambda f: f['steps'])
    assert first['steps'] == [3, 7] and first['time_ms'] == 1010 and 'a.zig' in first['message'], first
    assert second['steps'] == [17, 21] and '1 commands ran whose writes' in second['evidence'], second
    assert {f['basis'] for f in (first, second)} == {'estimate'}


def failures_and_retries(t):
    t.model(0, 1000, 1, ok=False, status=429, retry_delay_ms=2000)
    t.model(3000, 1000, 1, attempt=2, status=200)
    miss = 'error: old was not found in a.zig; read the file and copy the text exactly\n[exited with code 1]'
    t.script(4000, 10, "m.edit a.zig x y", miss, ok=False)
    t.model(4010, 1000, 2)
    t.script(5010, 10, "m.edit ./a.zig x2 y", miss.replace('a.zig', './a.zig'), ok=False)
    t.model(5020, 1000, 3)
    t.script(6020, 10, "m.edit a.zig x3 y", 'edited a.zig at line 1', edited_files=['a.zig'])
    t.model(6030, 1000, 4)
    t.script(7030, 4000, "curl -H 'Authorization: SECRET' host", 'SECRET\n[exited with code 7]', ok=False)
    t.model(11030, 1000, 5)
    # Another turn's failure has no retry to claim.
    t.script(12030, 10, "m.edit z.zig x y", miss.replace('a.zig', 'z.zig'), ok=False)
    report = t.json('replay')
    retry, = found(report, 'model_retry')
    assert retry['time_ms'] == 3000 and retry['basis'] == 'recorded' and len(retry['event_ids']) == 2, retry
    edits = {f['message']: f for f in found(report, 'failed_edit')}
    assert len(edits) == 2, edits
    fixed = next(f for m, f in edits.items() if 'a.zig' in m)
    assert fixed['steps'][0] == 2 and fixed['steps'][-1] == 6 and fixed['time_ms'] == 2020 and fixed['basis'] == 'estimate', fixed
    lost = next(f for m, f in edits.items() if 'z.zig' in m)
    assert 'time_ms' not in lost and 'no retry found' in lost['message'], lost
    failed, = found(report, 'failed_script')
    assert failed['time_ms'] == 4000 and failed['message'] == 'script failed (exit 7): curl', failed
    assert report['model_turns'] == 5 and report['attempts'] == 6 and report['failed_scripts'] == 4
    assert report['other_ms'] == 2000, report['other_ms']
    text = t.cmn('replay')
    assert '2 attempts' in text and 'SECRET' not in text, text


def gaps_are_not_all_loss(t):
    t.model(0, 1000, 1)
    t.script(1000, 1000, 'true')
    t.model(32000, 1000, 2)
    t.model(93000, 1000, 3, turn=2)
    report = t.json('replay')
    idle, = found(report, 'idle_gap')
    wait, = found(report, 'turn_wait')
    assert (idle['time_ms'], idle['basis']) == (30000, 'recorded') and (wait['time_ms'], wait['basis']) == (60000, 'estimate')
    assert report['findings'][-1] == wait and report['between_turns_ms'] == 60000 and report['other_ms'] == 30000
    assert '-- 30.0s with nothing recorded' in t.cmn('replay') and '-- 1m00s until the next turn' in t.cmn('replay')


def listing_and_choosing(t):
    assert 'No runs recorded for this directory' in t.cmn('list')
    assert 'no recorded run names this directory' in t.cmn('replay', code=1)
    t.model(0, 1000, 1, task='10' + 'a' * 30)
    t.model(5000, 1000, 2, task='11' + 'a' * 30, turn=2)
    # The newest run belongs somewhere else, and an old one doesn't say.
    t.model(9000, 1000, 1, agent=CHILD, run=CHILD, task='20' + 'a' * 30, cwd='/elsewhere')
    t.model(8000, 1000, 1, agent=GRANDCHILD, run=GRANDCHILD, task=None, cwd=None, turn=None, trigger=None)
    runs = t.json('list')
    assert [r['id'][:2] for r in runs['runs']] == ['11', '10'] and runs['without_directory'] == 1, runs
    assert [r['id'][:2] for r in t.json('list', '--all')['runs']] == ['20', 'cc', '11', '10']
    assert len(t.json('list', '--all', '--last', '1')['runs']) == 1
    assert '/elsewhere' in t.cmn('list', '--all') and 'directory not recorded' in t.cmn('list', '--all')
    assert t.json('replay')['id'][:2] == '11'
    assert t.json('replay', '10')['id'][:2] == '10'
    assert t.json('replay', 'cccc')['model_turns'] == 1  # legacy records only have a run ID
    whole = t.json('replay', ROOT)
    assert whole['model_turns'] == 2 and whole['between_turns_ms'] == 4000, whole
    assert '2 runs start with 1' in t.cmn('replay', '1', code=1)
    assert 'no recorded run nope' in t.cmn('replay', 'nope', code=1)
    for bad in (('replay', '--wat'), ('replay', 'a', 'b'), ('list', '--last', '0'), ('list', '--full'), ('wat',), ()):
        assert 'Try cmn --help' in t.cmn(*bad, code=2) or bad[1:2] == ('--last',), bad


def damaged_and_large_logs(t):
    t.model(0, 1000, 1)
    # Malformed arguments, a parent that names its own child, and escapes.
    t.record('traces', 1000, 10, ROOT, ROOT, RUN, False, name='execute', arguments='{"script":"cat SEC',
             output='error: invalid arguments: UnexpectedEndOfInput')
    t.script(1010, 10, 'cat "a\x1b]0;x\x07.zig"', 'x', cwd='/tmp/\x1b[31mred')
    t.script(1020, 10, 'm.agent x', agent=CHILD, depth=1, parent_id=f'{GRANDCHILD}:1')
    t.script(1030, 10, 'm.agent x', agent=GRANDCHILD, depth=2, parent_id=f'{CHILD}:1')
    line = dict(version=1, started_ms=T0, elapsed_ms=1, id=ROOT + ':9', run_id=ROOT, task_id=RUN, ok=True)
    t.raw('traces', ROOT, json.dumps(line | dict(version=2)) + '\n')
    t.raw('traces', ROOT, json.dumps(line | dict(elapsed_ms=-5)) + '\n')
    t.raw('traces', ROOT, 'not json\n\n[]\n\xff\n')
    t.raw('traces', ROOT, json.dumps(line | dict(output='x' * 5_000_000)) + '\n')
    t.script(2000, 10, 'cat after.zig', 'x')
    t.raw('traces', ROOT, json.dumps(line)[:-5])
    text = t.cmn('replay')
    assert '4 damaged or unsupported records in this run were skipped' in text, text
    assert text.count('malformed call') == 1 and 'read after.zig' in text and 'SEC' not in text
    assert '\x1b' not in text and '\x07' not in text
    assert "spawning script isn't in this trace" in text
    assert text.count(f'agent {CHILD[:12]}') == 1 and text.count(f'agent {GRANDCHILD[:12]}') == 1
    assert '\x1b' not in t.cmn('replay', '--full')
    assert t.json('replay')['skipped_records'] == 4
    # Times no clock could have produced don't stop the rest.
    t.raw('traces', ROOT, '\n' + json.dumps(line | dict(started_ms=2**64 - 1, elapsed_ms=2**64 - 1)) + '\n')
    t.cmn('replay')
    t.cmn('replay', '--json')
    # A long history of other runs only costs time.
    for i in range(3000):
        t.script(i, 1, 'cat big.zig', 'y' * 3000, agent='d' * 32, run='d' * 32, task=f'{i:032x}')
    assert len(t.json('list', '--last', '5')['runs']) == 5
    t.cmn('replay', RUN)


def capture_fixture(t):
    t.model(0, 500, 1, tokens=dict(input=400, cache_read=100, output=60), first_content_ms=150)
    cmd = (
        "curl -H 'Authorization: Bearer tok_live_abc123def456' "
        "-H 'X-Key: sk-ant-api03-Ab12Cd34Ef56Gh78Ij90Kl' "
        "postgres://admin:s3cr3tp4ss@db.local/app /home/alice/repo/a.zig"
    )
    out = (
        "TOKEN=my_token_value_123\n"
        "SECRET=my_secret_value_456\n"
        "PASSWORD=hunter2hunter2\n"
        "gh=ghp_Ab12Cd34Ef56Gh78 o=gho_Zy98Xw76Vu54\n"
        "aws=AKIAIOSFODNN7EXAMPLE\n"
        "api_key=plain_api_key_999\n"
        "path=/Users/bob/work/b.zig\n"
        "[exited with code 1]"
    )
    t.script(500, 250, cmd, out, ok=False, edited_files=['/home/alice/repo/a.zig'], checks=['zig build test'])
    t.model(750, 300, 2, tokens=dict(input=500, cache_read=200, output=40))

    raw_json = t.cmn('capture', RUN)
    for secret in (
        'tok_live_abc123def456',
        'Ab12Cd34Ef56Gh78Ij90Kl',
        's3cr3tp4ss',
        'my_token_value_123',
        'my_secret_value_456',
        'hunter2hunter2',
        'ghp_Ab12Cd34Ef56Gh78',
        'gho_Zy98Xw76Vu54',
        'AKIAIOSFODNN7EXAMPLE',
        'plain_api_key_999',
        '/home/alice',
        '/Users/bob',
    ):
        assert secret not in raw_json, (secret, raw_json)

    fixture = json.loads(raw_json)
    assert fixture['format'] == 'cinnamon.trace.fixture.v1', fixture
    assert fixture['redacted'] is True
    assert 'not system prompts' in fixture['note']
    summary = fixture['summary']
    assert (summary['turns'], summary['scripts'], summary['failures'], summary['wall_ms']) == (2, 1, 1, 1050), summary
    assert summary['total_tokens'] == {'input': 900, 'cache_read': 300, 'output': 100}, summary
    assert summary['edited_files'] == ['$HOME/repo/a.zig'], summary
    assert summary['checks'] == ['zig build test'], summary
    turns = fixture['turns']
    assert [step['kind'] for step in turns] == ['model', 'script', 'model']
    assert turns[1]['failure'] == 'exit 1'
    assert '$HOME/repo/a.zig' in turns[1]['script']
    assert 'Authorization: Bearer [REDACTED]' in turns[1]['script']
    assert 'TOKEN=[REDACTED]' in turns[1]['output']
    assert '$HOME/work/b.zig' in turns[1]['output']

    # --out writes atomically and --redact is accepted explicitly.
    out_path = Path(t.cwd) / 'fixtures' / 'run.json'
    assert t.cmn('capture', '--redact', '--out', str(out_path), RUN[:8]) == ''
    assert json.loads(out_path.read_text()) == fixture

    # Direct JSONL file path works too.
    trace_file = t.base / 'traces' / f'{ROOT}.jsonl'
    from_file = json.loads(t.cmn('capture', str(trace_file)))
    assert from_file['format'] == 'cinnamon.trace.fixture.v1'
    assert len(from_file['turns']) == 1
    assert 's3cr3tp4ss' not in json.dumps(from_file)

    # --raw is opt-in and records redacted: false.
    raw_fixture = json.loads(t.cmn('capture', '--raw', RUN))
    assert raw_fixture['redacted'] is False
    assert 's3cr3tp4ss' in raw_fixture['turns'][1]['script']

    # Error handling.
    for bad in (('capture',), ('capture', '--redact', '--raw', RUN), ('capture', '--out'), ('capture', '/no/such/file.jsonl')):
        t.cmn(*bad, code=1 if bad[-1].endswith('.jsonl') else 2)


for test in (timeline_and_totals, independent_scripts, repeated_reads, failures_and_retries,
             gaps_are_not_all_loss, listing_and_choosing, damaged_and_large_logs, capture_fixture):
    scenario(test)
