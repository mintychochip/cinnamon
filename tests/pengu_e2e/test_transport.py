import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from .transport import Browser


class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.end_headers()
        self.wfile.write(b'<body onload="window.loaded=true">fixture</body>')

    def log_message(self, *args):
        pass


class Transport(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        site = ThreadingHTTPServer(('127.0.0.1', 0), Fixture)
        cls.addClassCleanup(site.server_close)
        threading.Thread(target=site.serve_forever, daemon=True).start()
        cls.addClassCleanup(site.shutdown)
        cls.url = f'http://127.0.0.1:{site.server_port}/'
        cls.browser = Browser().__enter__()
        cls.addClassCleanup(cls.browser.close)

    def test_parallel_isolation(self):
        barrier = threading.Barrier(2, timeout=10)

        def worker(value):
            with self.browser.page() as page:
                page.goto(self.url)
                page.evaluate(f'document.cookie="id={value}"; localStorage.id="{value}"')
                barrier.wait()
                return page.evaluate('Promise.resolve([document.cookie, localStorage.id])')

        with ThreadPoolExecutor(2) as pool:
            self.assertEqual(list(pool.map(worker, 'ab')), [['id=a', 'a'], ['id=b', 'b']])

    def test_load_and_network(self):
        with self.browser.page() as page:
            page.goto(self.url)
            self.assertTrue(page.evaluate('window.loaded'))
            responses = [e['params']['response'] for e in page.events
                         if e['method'] == 'Network.responseReceived']
            self.assertIn((self.url, 200), [(r['url'], r['status']) for r in responses])
            self.assertEqual(page.trace[-2:], ['Page.navigate', 'Runtime.evaluate'])
            with self.assertRaisesRegex(RuntimeError, 'oops'):
                page.evaluate('Promise.reject(new Error("oops"))')

    def test_screenshot(self):
        with self.browser.page() as page, tempfile.TemporaryDirectory() as d:
            page.goto(self.url)
            path = Path(d, 'page.png')
            page.screenshot(path)
            self.assertTrue(path.read_bytes().startswith(b'\x89PNG\r\n\x1a\n'))
