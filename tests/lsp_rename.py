#!/usr/bin/env python3
"""Mock language server coverage for `cmn lsp rename` (run after zig build)."""
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest


BIN = Path(os.environ.get("CINNAMON_BIN", "zig-out/bin/cinnamon")).resolve()
SOURCE = '😀 foo\r\nfoo\r\n'.encode()
OTHER = b'prefix foo suffix\n'


def receive():
    pipe = sys.stdin.buffer
    header = {}
    while line := pipe.readline():
        if line == b'\r\n':
            return json.loads(pipe.read(int(header[b'content-length'])))
        key, value = line.split(b':', 1)
        header[key.lower()] = value.strip()
    raise EOFError


def send(message):
    body = json.dumps({'jsonrpc': '2.0', **message}).encode()
    sys.stdout.buffer.write(f'Content-Length: {len(body)}\r\n\r\n'.encode() + body)
    sys.stdout.buffer.flush()


def edit(line, start, end, text='bar', *, end_line=None):
    return {'range': {'start': {'line': line, 'character': start},
                      'end': {'line': line if end_line is None else end_line,
                              'character': end}}, 'newText': text}


def server():
    mode = os.environ['MOCK_MODE']
    init = receive()
    assert init['method'] == 'initialize'
    assert init['params']['rootUri'] == Path.cwd().as_uri()
    assert init['params']['capabilities']['workspace']['workspaceEdit']['documentChanges']
    assert init['params']['capabilities']['textDocument']['rename'] == {'prepareSupport': False}
    enc = {'utf8': 'utf-8', 'utf32': 'utf-32'}.get(mode)
    cap = {'renameProvider': False if mode == 'no-provider' else {'prepareProvider': True}}
    if enc:
        cap['positionEncoding'] = enc
    send({'id': init['id'], 'result': {'capabilities': cap}})
    if mode == 'no-provider':
        return
    assert receive()['method'] == 'initialized'
    opened = receive()
    assert opened['method'] == 'textDocument/didOpen'
    doc = opened['params']['textDocument']
    assert doc['version'] == 1 and doc['languageId'] == 'zig'
    assert doc['text'].encode() == SOURCE
    request = receive()
    assert request['method'] == 'textDocument/rename'
    column = {'utf-8': 5, 'utf-32': 2}.get(enc, 3)
    assert request['params'] == {'textDocument': {'uri': doc['uri']},
                                 'position': {'line': 0, 'character': column},
                                 'newName': 'bar'}
    send({'id': 'cfg', 'method': 'workspace/configuration', 'params': {'items': [{}]}})
    assert receive()['result'] == [None]
    send({'id': 'apply', 'method': 'workspace/applyEdit', 'params': {'edit': {}}})
    assert receive()['result']['applied'] is False
    first = [edit(0, column, column + 3), edit(1, 0, 3)]
    other_uri = (Path.cwd() / 'sub' / 'other #.zig').as_uri()
    other = [edit(0, 7, 10)]
    result = {'changes': {doc['uri']: first, other_uri: other}}
    if mode in ('docs', 'docs-zero', 'unopened-version', 'annotation', 'confirmation'):
        result = {'documentChanges': [
            {'textDocument': {'uri': doc['uri'], 'version': 1}, 'edits': first},
            {'textDocument': {'uri': other_uri, 'version': {
                'docs-zero': 0, 'unopened-version': 1}.get(mode)}, 'edits': other},
        ]}
        if mode in ('annotation', 'confirmation'):
            other[0]['annotationId'] = 'caller'
            result['changeAnnotations'] = {'caller': {'label': 'Update caller',
                                                       'needsConfirmation': mode == 'confirmation'}}
    elif mode == 'version':
        result = {'documentChanges': [
            {'textDocument': {'uri': doc['uri'], 'version': 9}, 'edits': first},
        ]}
    elif mode == 'resource':
        result = {'documentChanges': [
            {'textDocument': {'uri': doc['uri'], 'version': 1}, 'edits': first},
            {'kind': 'delete', 'uri': other_uri},
        ]}
    elif mode == 'outside':
        result['changes'][(Path.cwd().parent / 'outside.zig').as_uri()] = other
    elif mode == 'symlink':
        result['changes'][(Path.cwd() / 'escape.zig').as_uri()] = other
    elif mode == 'symlink-dir':
        result['changes'][(Path.cwd() / 'escape-dir' / 'outside.zig').as_uri()] = other
    elif mode == 'out-of-line':
        other.append(edit(0, 17, 19))
    elif mode == 'split-surrogate':
        first.append(edit(0, 1, 2))
    elif mode == 'overlap':
        other.append(edit(0, 8, 11))
    elif mode == 'same-offset':
        first[:] = [edit(1, 0, 0, 'pre'), edit(1, 0, 0, '-'), edit(1, 0, 3)]
        del result['changes'][other_uri]
    elif mode == 'multi-line':
        first[:] = [edit(0, column, 3, end_line=1)]
        del result['changes'][other_uri]
    elif mode == 'changed':
        (Path.cwd() / 'source.zig').write_bytes(b'changed while waiting\n')
    elif mode == 'null':
        result = None
    elif mode == 'error':
        send({'id': request['id'], 'error': {'code': -32602, 'message': 'not a symbol'}})
        return
    send({'id': request['id'], 'result': result})


class RenameTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.project = root / 'project'
        (self.project / 'sub').mkdir(parents=True)
        self.source = self.project / 'source.zig'
        self.other = self.project / 'sub' / 'other #.zig'
        self.outside = root / 'outside.zig'
        self.source.write_bytes(SOURCE)
        self.other.write_bytes(OTHER)
        self.outside.write_bytes(OTHER)
        (self.project / 'escape.zig').symlink_to(self.outside)
        (self.project / 'escape-dir').symlink_to(root, target_is_directory=True)
        mock = root / 'zls'
        mock.write_text(f'#!{sys.executable}\n'
                        f'import runpy\nrunpy.run_path({str(Path(__file__).resolve())!r})["server"]()\n')
        mock.chmod(0o700)
        self.env = {**os.environ, 'PATH': str(root) + os.pathsep + os.environ['PATH']}

    def invoke(self, mode, *args, worker=False):
        prefix = ('--cinnamon-tool', 'rename') if worker else ('lsp', 'rename')
        return subprocess.run([BIN, *prefix, *args], cwd=self.project,
                              env={**self.env, 'MOCK_MODE': mode}, umask=0o077,
                              timeout=15, text=True, capture_output=True)

    def unchanged(self):
        self.assertEqual(self.source.read_bytes(), SOURCE)
        self.assertEqual(self.other.read_bytes(), OTHER)
        self.assertEqual(self.outside.read_bytes(), OTHER)

    def test_preview_and_apply_changes(self):
        self.source.chmod(0o751)
        preview = self.invoke('changes', 'source.zig', '1', '6', 'bar')
        self.assertEqual(preview.returncode, 0, preview.stderr)
        self.assertIn('3 text edit(s) in 2 file(s)', preview.stdout)
        self.assertIn('1:6-1:9 "foo" -> "bar"', preview.stdout)
        self.assertIn('"sub/other #.zig"', preview.stdout)
        self.unchanged()
        applied = self.invoke('changes', '--apply', 'source.zig', '1', '6', 'bar')
        self.assertEqual(applied.returncode, 0, applied.stderr)
        self.assertEqual(self.source.read_bytes(), SOURCE.replace(b'foo', b'bar'))
        self.assertEqual(self.other.read_bytes(), OTHER.replace(b'foo', b'bar'))
        self.assertEqual(stat.S_IMODE(self.source.stat().st_mode), 0o751)

    def test_worker_document_changes_and_encodings(self):
        for mode in ('docs', 'docs-zero', 'annotation', 'utf8', 'utf32', 'same-offset', 'multi-line'):
            with self.subTest(mode=mode):
                result = self.invoke(mode, '--apply', str(self.source), '1', '6', 'bar', worker=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                expected = {'same-offset': SOURCE.replace(b'\r\nfoo', b'\r\npre-bar'),
                            'multi-line': '😀 bar\r\n'.encode()}.get(mode, SOURCE.replace(b'foo', b'bar'))
                self.assertEqual(self.source.read_bytes(), expected)
                self.source.write_bytes(SOURCE)
                self.other.write_bytes(OTHER)

    def test_reject_entire_workspace_edit(self):
        for mode, message in [('resource', 'only text edits'), ('outside', 'current directory'),
                              ('symlink', 'symlinks'), ('symlink-dir', 'symlinks'),
                              ('out-of-line', 'invalid range'), ('split-surrogate', 'invalid range'),
                              ('overlap', 'overlapping'), ('version', 'version'),
                              ('unopened-version', 'version'), ('confirmation', 'separate confirmation'),
                              ('null', 'no workspace edit'), ('error', 'not a symbol'),
                              ('no-provider', 'does not advertise rename')]:
            with self.subTest(mode=mode):
                result = self.invoke(mode, '--apply', 'source.zig', '1', '6', 'bar')
                self.assertEqual(result.returncode, 1, result)
                self.assertIn(message, result.stderr)
                self.unchanged()

    def test_bad_input_and_concurrent_change(self):
        result = self.invoke('changes', 'source.zig', '1', '2', 'bar')
        self.assertEqual(result.returncode, 2, result)
        self.assertIn('UTF-8 byte column 2', result.stderr)
        self.unchanged()
        result = self.invoke('changed', '--apply', 'source.zig', '1', '6', 'bar')
        self.assertEqual(result.returncode, 1, result)
        self.assertIn('file changed during rename', result.stderr)
        self.assertEqual(self.source.read_bytes(), b'changed while waiting\n')
        self.assertEqual(self.other.read_bytes(), OTHER)


if __name__ == '__main__':
    unittest.main()
