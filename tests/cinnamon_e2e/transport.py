"""Synchronous CDP for local fixtures. Each page owns one browser socket."""
import base64
import errno
import json
import os
import subprocess
import tempfile
import time
from contextlib import closing, contextmanager
from pathlib import Path

import websocket


# Let headless fixtures complete all compositor stages per frame
# without waiting for display vsync. Use paced=True for timing-sensitive apps.
FAST_FRAMES = ("--disable-frame-rate-limit", "--disable-gpu-vsync",
               "--run-all-compositor-stages-before-draw")


class Browser:
    def __init__(self, executable=None, *, paced=False, headed=False):
        self.headed = headed
        self.flags = () if paced or headed else FAST_FRAMES
        self.executable = executable or os.getenv('CINNAMON_CHROME') or 'google-chrome'

    def __enter__(self):
        self.profile = tempfile.TemporaryDirectory()
        args = [self.executable, *self.flags, '--no-first-run', '--no-default-browser-check',
                '--remote-debugging-port=0', '--user-data-dir=' + self.profile.name]
        if not self.headed:
            args.append("--headless")
        if os.geteuid() == 0:  # Chromium refuses to run sandboxed as root.
            args.append('--no-sandbox')
        try:
            self.process = subprocess.Popen([*args, 'about:blank'], stderr=subprocess.DEVNULL)
            active = Path(self.profile.name, 'DevToolsActivePort')
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if self.process.poll() is not None:
                    raise RuntimeError(f'Chromium exited with status {self.process.returncode}')
                if active.exists():
                    lines = active.read_text().splitlines()
                    if len(lines) == 2:
                        self.url = f'ws://127.0.0.1:{lines[0]}{lines[1]}'
                        return self
                time.sleep(.02)
            raise TimeoutError('Waiting for Chromium DevToolsActivePort')
        except BaseException:
            self.close()
            raise

    def close(self):
        try:
            if getattr(self, 'process', None) and self.process.poll() is None:
                self.process.terminate()
                try:
                    self.process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait()
        finally:
            # A Chrome utility process may still be flushing its profile.
            for attempt in range(4):
                try:
                    self.profile.cleanup()
                    break
                except OSError as error:
                    if error.errno != errno.ENOTEMPTY or attempt == 3:
                        raise
                    time.sleep(.05)

    def __exit__(self, *exc):
        self.close()

    @contextmanager
    def page(self):
        with closing(websocket.create_connection(self.url, timeout=10, suppress_origin=True,
                                                 http_no_proxy=['127.0.0.1'])) as ws:
            yield Page(ws)


class Page:
    def __init__(self, ws):
        self.ws = ws
        self.events = []
        self.trace = []
        self.session = None
        self.frame_id = None
        # Socket closure disposes the context, even if page setup fails.
        context = self.send('Target.createBrowserContext', {'disposeOnDetach': True})
        target = self.send('Target.createTarget', {'url': 'about:blank', **context})
        self.session = self.send('Target.attachToTarget', {'flatten': True, **target})['sessionId']
        self.send('Network.enable')
        self.send('Page.enable')
        self.send('Page.setLifecycleEventsEnabled', {'enabled': True})

    def _receive(self, deadline):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(self.trace[-1])
        self.ws.settimeout(remaining)
        msg = json.loads(self.ws.recv())
        if 'method' in msg:
            self.events.append(msg)
        return msg

    def send(self, method, params=None):
        self.trace.append(method)
        request = {'id': len(self.trace), 'method': method, 'params': params or {}}
        if self.session:
            request['sessionId'] = self.session
        self.ws.send(json.dumps(request))
        deadline = time.monotonic() + 10
        while True:
            msg = self._receive(deadline)
            if msg.get('id') == request['id']:
                if 'error' in msg:
                    raise RuntimeError(f"{method}: {msg['error']}")
                return msg['result']

    def goto(self, url):
        start = len(self.events)
        nav = self.send('Page.navigate', {'url': url})
        if 'errorText' in nav:
            raise RuntimeError(f"{url}: {nav['errorText']}")
        self.frame_id = nav['frameId']
        if 'loaderId' not in nav:  # Same-document navigation.
            return
        deadline = time.monotonic() + 10
        # Load can arrive before the navigation response, including for about:blank.
        while True:
            if start == len(self.events):
                self._receive(deadline)
                continue
            event = self.events[start]
            start += 1
            if event['method'] == 'Page.lifecycleEvent':
                p = event['params']
                if p['name'] == 'load' and p['loaderId'] == nav['loaderId']:
                    return

    def evaluate(self, expression):
        reply = self.send('Runtime.evaluate', {'expression': expression, 'awaitPromise': True,
                                                'returnByValue': True})
        if 'exceptionDetails' in reply:
            details = reply['exceptionDetails']
            raise RuntimeError(details.get('exception', {}).get('description', details['text']))
        return reply['result'].get('value')

    def screenshot(self, path):
        data = self.send('Page.captureScreenshot', {'format': 'png'})['data']
        Path(path).write_bytes(base64.b64decode(data))
