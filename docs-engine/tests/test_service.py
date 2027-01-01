"""Offline tests for the local page's server."""
from __future__ import annotations

from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import socket
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

ENGINE_ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ENGINE_ROOT), str(ENGINE_ROOT / "tests")]

from docs_engine.config import load_config
from docs_engine.panel import PanelError
from docs_engine.service import Service, service_status, start_service, stop_service
from test_autopilot import _make_repo


class ServiceTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.cfg = load_config(_make_repo(root), root=root)

    def _serve(self, **kw) -> tuple[Service, str]:
        service = Service(self.cfg, **kw)
        server = ThreadingHTTPServer(("127.0.0.1", 0), service.handler())
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return service, f"http://127.0.0.1:{server.server_address[1]}"

    def _post(self, url: str, body: bytes = b"{}", **headers: str) -> tuple[int, dict]:
        try:
            with urllib.request.urlopen(urllib.request.Request(url, data=body, headers=headers), timeout=10) as reply:
                return reply.status, json.loads(reply.read())
        except urllib.error.HTTPError as exc:
            with exc:
                return exc.code, json.loads(exc.read())

    def test_page_is_rebuilt_when_docs_change(self) -> None:
        service, url = self._serve(interval=0.1)
        threading.Thread(target=service._watch, daemon=True).start()
        self.addCleanup(service.stop.set)

        def shows(text: str) -> bool:
            for _ in range(100):
                try:
                    with urllib.request.urlopen(url, timeout=5) as reply:
                        if text in reply.read().decode():
                            return True
                except urllib.error.HTTPError as exc:
                    exc.close()
                time.sleep(0.1)
            return False

        self.assertTrue(shows("Settings guide."))
        page = self.cfg.page_path("settings")
        page.write_text(page.read_text() + "\nBrand new line.\n", encoding="utf-8")
        self.assertTrue(shows("Brand new line."))

    def test_only_this_page_and_token_holders_can_act(self) -> None:
        service, url = self._serve()
        service.panel.act = lambda action, body: f"did {action}"
        act = url + "/api/autopilot/run"
        self.assertEqual(self._post(act, Origin="https://evil.example")[0], 403)
        self.assertEqual(self._post(act, Host="evil.example")[0], 403)
        self.assertEqual(self._post(act, Origin=url), (200, {"message": "did run"}))
        self.assertEqual(self._post(act, b"{nope")[0], 400)
        self.assertEqual(self._post(url + "/api/trigger")[0], 404)
        service, url = self._serve(token="secret")
        service.panel.act = lambda action, body: "ok"
        act = url + "/api/autopilot/run"
        self.assertEqual(self._post(act)[0], 401)
        self.assertEqual(self._post(act, Authorization="Bearer secret")[0], 200)

    def test_refusals_reach_the_page(self) -> None:
        service, url = self._serve()

        def refuse(action: str, body: dict) -> str:
            raise PanelError("The pull request changed since you read it.")

        service.panel.act = refuse
        self.assertEqual(self._post(url + "/api/autopilot/merge"), (409, {"error": "The pull request changed since you read it."}))

    def test_runs_in_the_background_and_stops(self) -> None:
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        self.assertTrue(start_service(self.cfg, port=port)["running"])
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/status", timeout=10) as reply:
                self.assertTrue(json.loads(reply.read())["running"])
        finally:
            self.assertTrue(stop_service(self.cfg)["stopped"])
        self.assertFalse(service_status(self.cfg)["running"])


if __name__ == "__main__":
    unittest.main()
