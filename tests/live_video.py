#!/usr/bin/env python3
"""Exercise local and HTTP video playback in the real interactive pin."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import pexpect
import subprocess
import sys
import tempfile
import threading
import time


class Feed(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Type', 'video/mp2t')
        self.end_headers()
        self.wfile.write(self.server.payload)
        # No EOF. The composer must still process /unpin and reap FFmpeg.
        self.server.done.wait(15)


def main():
    default = Path(__file__).resolve().parents[1] / 'zig-out/bin/cinnamon'
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else default).resolve()
    with tempfile.TemporaryDirectory() as folder, ThreadingHTTPServer(('127.0.0.1', 0), Feed) as server:
        root = Path(folder)
        env = dict(PATH=os.environ['PATH'], HOME=folder, CINNAMON_CONFIG_DIR=folder,
                   XDG_STATE_HOME=folder, XDG_RUNTIME_DIR=folder, TERM='xterm-256color',
                   CINNAMON_MOUSE='0', CINNAMON_CHRISTMAS='0', CINNAMON_DECIDER='off', CINNAMON_CLASSIFY='off')
        subprocess.run([binary, 'settings', 'trust', 'add'], cwd=root, env=env,
                       check=True, stdout=subprocess.DEVNULL)
        clip = root / 'colors.mp4'
        subprocess.run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i',
                        'color=red:s=96x48:r=24:d=1[a];color=blue:s=96x48:r=24:d=1[b];[a][b]concat',
                        '-c:v', 'mpeg4', clip], check=True)
        server.payload = subprocess.check_output(['ffmpeg', '-v', 'error', '-stream_loop', '5',
                                                 '-i', clip, '-c:v', 'mpeg2video', '-f', 'mpegts', '-'])
        server.done = threading.Event()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with pexpect.spawn(str(binary), ['--base-url', 'http://127.0.0.1:9/v1', '--model', 'mock-1'],
                               cwd=root, env=env, dimensions=(36, 90), encoding='utf8', timeout=8) as proc:
                proc.expect_exact('Ask cinnamon')
                proc.send('/pin my clip.mp4\r')
                proc.expect_exact('Waiting for video')
                clip.rename(root / 'my clip.mp4')
                red = r'38;2;25\d;\d;\dm█'
                blue = r'38;2;\d;\d;25\dm█'
                proc.expect(red)
                proc.expect(blue)
                proc.send("/pin my clip.mp4\r")  # replay in the same viewport
                proc.expect(red)
                proc.expect(blue)
                proc.send(f'/pin http://127.0.0.1:{server.server_port}/feed\r')
                proc.expect(red)
                proc.expect(blue)

                # Only inspect this session's children, not unrelated processes.
                children = Path(f'/proc/{proc.pid}/task/{proc.pid}/children')
                active = [Path('/proc', pid) for pid in children.read_text().split()
                          if Path('/proc', pid, 'comm').read_text().strip() == 'ffmpeg']
                assert len(active) == 1, active
                proc.send('/unpin\r')
                for _ in range(40):
                    if not active[0].exists():
                        break
                    time.sleep(.05)
                assert not active[0].exists(), 'decoder survived /unpin'
                proc.send('/exit\r')
                proc.expect(pexpect.EOF, timeout=3)
            env["TERM"] = "xterm-kitty"
            with pexpect.spawn(str(binary), ["--base-url", "http://127.0.0.1:9/v1", "--model", "mock-1"],
                               cwd=root, env=env, dimensions=(36, 90), encoding="utf8", timeout=8) as proc:
                proc.expect_exact("Ask cinnamon")
                proc.send("/pin my clip.mp4\r")
                upload = r"\x1b_Ga=t,q=2,f=24,s=384,v=192,o=z,i=(\d+),m=[01];"
                proc.expect(upload)
                first = proc.match[1]
                proc.expect_exact(f"a=p,U=1,q=2,i={first},p=1,c=48,r=12")
                proc.expect_exact(f"a=d,d=I,q=2,i={first}")
                proc.expect(upload)
                second = proc.match[1]
                assert first != second
                proc.expect_exact(f"a=p,U=1,q=2,i={second},p=1,c=48,r=12")
                proc.send("/unpin\r")
                proc.expect_exact(f"a=d,d=I,q=2,i={second}")
                proc.send("/exit\r")
                proc.expect(pexpect.EOF)
        finally:
            server.done.set()
            server.shutdown()
    print('ok: local video, HTTP feed and unpin during playback')


if __name__ == '__main__':
    main()
