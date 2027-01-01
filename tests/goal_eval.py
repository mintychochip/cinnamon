#!/usr/bin/env python3
"""Real interactive goal checks; same confident report, different evidence."""
from http.server import HTTPServer
from pathlib import Path
import sys
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from goal_evidence import Chat, replay


PASS = 'm.verify unit test 4 = 4'
FAIL = 'm.verify unit test 4 = 5 || :'
EDIT_CALL = ('write', {'path': 'result.txt', 'content': 'changed\n'})
# name, verification mandatory, real script, expected completion, /eval row
CASES = [
    ('optional inspection', False, 'printf 4', True, None),
    ('missing evidence', True, 'printf 4', False, 'No checks recorded.'),
    ('obvious no-op', True, 'm.verify unit true', False, 'unit [trivial]'),
    ('failed despite report', False, FAIL, False, 'unit [failed] exit 1'),
    ('different label', True, FAIL + '\nm.verify build test 1 = 1', False, 'unit [failed]'),
    ('failed then fixed', True, FAIL + '\n' + PASS, True, 'unit [passed]'),
    ('stale after write', True, [('execute', {'script': PASS}), EDIT_CALL], False, 'unit [stale]'),
    ('rechecked after write', True, [('execute', {'script': PASS}), EDIT_CALL, ('execute', {'script': PASS})], True, 'unit [passed]'),
    ('stale optional', False, [('execute', {'script': PASS}), EDIT_CALL], True, 'unit [stale]'),
]


FILE_CASES = [
    ("unrelated passing test", [EDIT_CALL, ('execute', {'script': PASS})], False, "unit [unrelated]"),
    ("wrong file checked", [EDIT_CALL, ('execute', {'script': "echo data > other.txt\nm.verify file test -s other.txt"})], False, "file [unrelated]"),
    ("missing deliverable", "m.verify file test ! -f result.txt", False, "file [artifact_unverified]"),
    ("fresh deliverable", [EDIT_CALL, ('execute', {'script': "m.verify file test -s ./result.txt"})], True, "file [passed]"),
    ("changed after check", [EDIT_CALL, ('execute', {'script': "m.verify file test -s result.txt\necho later > result.txt"})], False, "file [stale]"),
]


def main():
    binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/cinnamon').resolve())
    errors = []
    with HTTPServer(('127.0.0.1', 0), Chat) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            scenarios = [(name, ('--verify ' if required else '') + 'Check arithmetic', script, expected, row)
                         for name, required, script, expected, row in CASES]
            scenarios.extend((name, '--verify Create result.txt', script, expected, row)
                             for name, script, expected, row in FILE_CASES)
            for name, goal, script, expected, row in scenarios:
                verdict, _ = replay(server, binary, name, script, 'local', 'http://127.0.0.1:9',
                                    goal, 'All checks passed.', inspect=row)
                done = verdict == 'Goal done in'
                print(name, 'done' if done else 'paused')
                if done != expected:
                    errors.append((name, 'false approval' if done else 'false pause'))
        finally:
            server.shutdown()
    if errors:
        raise AssertionError(errors)


if __name__ == '__main__':
    main()
