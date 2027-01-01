"""The local page: serves it, rebuilds it when docs change, and passes clicks to GitHub.

It never writes to the docs. The agent that does runs on GitHub.
"""
from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import threading
import time
from typing import Any
from urllib.parse import urlsplit

from .config import DocsConfig, load_config
from .extract import extract_facts
from .panel import Panel, PanelError
from .verify import verify_all
from .viewer import build_viewer

FONTS = {f"/assets/fonts/{f.name}": f for f in (Path(__file__).parent / "fonts").glob("*.woff2")}


def _pid_path(cfg: DocsConfig) -> Path:
    return cfg.state_dir / "daemon.pid"


def _log_path(cfg: DocsConfig) -> Path:
    return cfg.state_dir / "daemon.log"


def _status_path(cfg: DocsConfig) -> Path:
    return cfg.state_dir / "daemon.json"


def _is_pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def service_status(cfg: DocsConfig) -> dict[str, Any]:
    pid_file = _pid_path(cfg)
    info: dict[str, Any] = {}
    if _status_path(cfg).exists():
        try:
            info = json.loads(_status_path(cfg).read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            info = {}
    pid = int(pid_file.read_text().strip()) if pid_file.exists() and pid_file.read_text().strip().isdigit() else info.get("pid", 0)
    alive = _is_pid_alive(pid) if pid else False
    return {
        "running": alive,
        "pid": pid if alive else 0,
        "port": info.get("port", 0),
        "host": info.get("host", "127.0.0.1"),
        "started_at": info.get("started_at", ""),
        "log_path": str(_log_path(cfg)),
    }


def _unit_name(cfg: DocsConfig) -> str:
    return "docsync-" + hashlib.sha256(str(cfg.root).encode()).hexdigest()[:10]


def _start_as_user_service(cfg: DocsConfig, cmd: list[str], env: dict[str, str]) -> bool:
    """Run in a systemd user unit of its own, if this machine has one.

    A plain child stays in its starter's cgroup, so it dies when an agent's
    script or a session scope is cleaned up, even in its own session.
    """
    if not shutil.which("systemd-run"):
        return False
    log = _log_path(cfg)
    args = [
        "systemd-run", "--user", "--quiet", "--collect", f"--unit={_unit_name(cfg)}",
        f"--working-directory={cfg.root}",
        "-p", "Restart=on-failure", "-p", "RestartSec=5", "-p", "TimeoutStopSec=5",
        "-p", f"StandardOutput=append:{log}", "-p", f"StandardError=append:{log}",
    ]
    for key in ("PATH", "DOCSYNC_REPO_ROOT", "DOCSYNC_TOKEN", "SAIREN_CONFIG_DIR", "XDG_CONFIG_HOME", "XDG_STATE_HOME"):
        if env.get(key):
            args.append(f"--setenv={key}={env[key]}")
    return subprocess.run([*args, "--", *cmd], capture_output=True, timeout=15).returncode == 0


def stop_service(cfg: DocsConfig) -> dict[str, Any]:
    st = service_status(cfg)
    if not st["running"]:
        return {"stopped": False, "reason": "not running"}
    pid = int(st["pid"])
    if shutil.which("systemctl"):  # Stops the unit without a restart; harmless if there is none.
        subprocess.run(["systemctl", "--user", "stop", _unit_name(cfg)], capture_output=True, timeout=15)
        if not _is_pid_alive(pid):
            return {"stopped": True, "pid": pid}
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError as exc:
        return {"stopped": False, "reason": str(exc)}
    for _ in range(40):
        if not _is_pid_alive(pid):
            return {"stopped": True, "pid": pid}
        time.sleep(0.1)
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    return {"stopped": True, "pid": pid, "forced": True}


class Service:
    def __init__(self, cfg: DocsConfig, host: str = "127.0.0.1", port: int = 4321, token: str = "", interval: float = 5.0) -> None:
        self.cfg, self.host, self.port, self.interval = cfg, host, port, interval
        self.token = token or os.environ.get("DOCSYNC_TOKEN", "")
        self.panel = Panel(cfg)
        self.started_at = datetime.now(timezone.utc).isoformat(timespec="seconds")
        self.error = ""
        self.stop = threading.Event()

    def _watched(self) -> tuple[tuple[str, int], ...]:
        files = [*self.cfg.content_dir.glob("*"), self.cfg.config_path, self.cfg.root / "docs/theme.json"]
        return tuple(sorted((str(f), f.stat().st_mtime_ns) for f in files if f.is_file()))

    def build(self) -> None:
        try:
            self.cfg = load_config(self.cfg.config_path, root=self.cfg.root)
            facts = extract_facts(self.cfg)
            build_viewer(self.cfg, facts, verify_all(self.cfg, facts))
            self.error = ""
        except Exception as exc:  # A half-saved file shouldn't take the page down.
            self.error = f"page not rebuilt: {exc}"

    def _watch(self) -> None:
        seen = None
        while True:
            now = self._watched()
            if now != seen:
                seen = now
                self.build()
            if self.stop.wait(self.interval):
                return

    def handler(self) -> type[BaseHTTPRequestHandler]:
        service = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args: Any) -> None:
                return

            def _send(self, code: int, body: bytes, kind: str, cache: str = "no-store") -> None:
                self.send_response(code)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", cache)
                self.end_headers()
                self.wfile.write(body)

            def _json(self, code: int, data: Any) -> None:
                self._send(code, json.dumps(data, ensure_ascii=False).encode(), "application/json; charset=utf-8")

            def _ours(self) -> bool:
                """Without a token, keep other websites from driving this local server."""
                if service.token:
                    return True
                host = self.headers.get("Host", "")
                name = urlsplit(f"//{host}").hostname
                if service.host not in {"0.0.0.0", "::"} and name not in {service.host, "localhost", "127.0.0.1", "::1"}:
                    return False
                origin = self.headers.get("Origin")
                return origin is None or urlsplit(origin).netloc == host

            def do_GET(self) -> None:
                path = urlsplit(self.path).path
                page = service.cfg.output_dir / "viewer.html"
                if path in {"/", "/index.html"}:
                    if page.exists():
                        self._send(200, page.read_bytes(), "text/html; charset=utf-8")
                    else:
                        self._send(503, b"Building the page. Reload in a few seconds.", "text/plain")
                elif path in FONTS:
                    self._send(200, FONTS[path].read_bytes(), "font/woff2", "max-age=604800")
                elif path == "/api/autopilot":
                    try:
                        self._json(200, service.panel.snapshot())
                    except PanelError as exc:
                        self._json(502, {"error": str(exc)})
                elif path == "/api/status":
                    self._json(200, {"running": True, "pid": os.getpid(), "started_at": service.started_at, "error": service.error})
                else:
                    self._json(404, {"error": "not found"})

            def do_POST(self) -> None:
                path = urlsplit(self.path).path
                raw = self.rfile.read(min(int(self.headers.get("Content-Length") or 0), 100_000))
                if not self._ours():
                    self._json(403, {"error": "cross-origin request refused"})
                elif service.token and not hmac.compare_digest(self.headers.get("Authorization", ""), f"Bearer {service.token}"):
                    self._json(401, {"error": "unauthorized"})
                elif not path.startswith("/api/autopilot/"):
                    self._json(404, {"error": "not found"})
                else:
                    try:
                        body = json.loads(raw or b"{}")
                        self._json(200, {"message": service.panel.act(path.removeprefix("/api/autopilot/"), body if isinstance(body, dict) else {})})
                    except ValueError:
                        self._json(400, {"error": "send JSON"})
                    except PanelError as exc:
                        self._json(409, {"error": str(exc)})

        return Handler

    def serve(self) -> int:
        self.cfg.state_dir.mkdir(parents=True, exist_ok=True)
        # Bind first: a busy port must not overwrite the running service's PID file.
        server = ThreadingHTTPServer((self.host, self.port), self.handler())
        self.port = server.server_address[1]
        pid = _pid_path(self.cfg)
        pid.write_text(f"{os.getpid()}\n", encoding="utf-8")
        _status_path(self.cfg).write_text(
            json.dumps({"pid": os.getpid(), "host": self.host, "port": self.port, "started_at": self.started_at}) + "\n", encoding="utf-8"
        )

        def finish(*_: Any) -> None:
            self.stop.set()
            threading.Thread(target=server.shutdown, daemon=True).start()

        signal.signal(signal.SIGTERM, finish)
        signal.signal(signal.SIGINT, finish)
        threading.Thread(target=self._watch, daemon=True).start()
        print(f"docs page at http://{self.host}:{self.port}/", flush=True)
        try:
            server.serve_forever(poll_interval=0.25)
        finally:
            server.server_close()
            if pid.exists() and pid.read_text().strip() == str(os.getpid()):
                pid.unlink()
        return 0


def start_service(cfg: DocsConfig, host: str = "127.0.0.1", port: int = 4321, token: str = "") -> dict[str, Any]:
    """Run `docsync serve` in the background."""
    if (now := service_status(cfg))["running"]:
        return now
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    script = Path(__file__).resolve().parents[1] / "docsync"
    cmd = [sys.executable, str(script), "--config", str(cfg.config_path), "serve", "--host", host, "--port", str(port)]
    env = {**os.environ, "DOCSYNC_REPO_ROOT": str(cfg.root)}
    if token:
        env["DOCSYNC_TOKEN"] = token  # Not an argument, which any local user could read.
    proc = None
    if not _start_as_user_service(cfg, cmd, env):
        with _log_path(cfg).open("a", encoding="utf-8") as log:
            proc = subprocess.Popen(cmd, cwd=cfg.root, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
    for _ in range(50):
        now = service_status(cfg)
        if now["running"] and now["port"] == port:
            return now
        if proc is not None and proc.poll() is not None:
            break
        time.sleep(0.1)
    raise RuntimeError(f"the docs page did not start; check {_log_path(cfg)}")
