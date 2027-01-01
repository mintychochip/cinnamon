"""Separate background daemon & HTTP webhook/control plane (Mintlify Dispatcher model)."""
from __future__ import annotations

from datetime import datetime, timezone
import hashlib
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
from urllib.parse import parse_qs, urlsplit
import urllib.request

from .config import DocsConfig, load_config
from .extract import sha256_path
from .gaps import fingerprint
from .panel import Panel, PanelError
from .proposals import ProposalError
from .worker import approve_run, load_memory, load_runs, pending_runs, record_review_decision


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


def get_daemon_status(cfg: DocsConfig) -> dict[str, Any]:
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
        "isolation": info.get("isolation", "stage"),
        "runner": info.get("runner", "mock"),
        "started_at": info.get("started_at", ""),
        "last_run": info.get("last_run"),
        "cycle_count": info.get("cycle_count", 0),
        "log_path": str(_log_path(cfg)),
    }


def _snapshot_watched_hashes(cfg: DocsConfig) -> dict[str, str]:
    tracked: set[str] = set()
    for meta in cfg.pages.values():
        tracked.update(meta.get("sources", []))
    return {src: sha256_path(cfg.root / src) for src in sorted(tracked)}


def _spawn_worker_subprocess(
    cfg: DocsConfig,
    trigger: str,
    isolation: str,
    runner: str,
    runner_cmd: str | None,
    auto_regen: bool,
    auto_blocks: bool,
    changed: list[str] | None = None,
) -> dict[str, Any]:
    """Run each self-update cycle in its own isolated OS worker subprocess."""
    engine_dir = Path(__file__).resolve().parents[1]
    cmd = [
        sys.executable,
        str(engine_dir / "docsync"),
        "--config",
        str(cfg.config_path),
        "worker-run",
        "--trigger",
        trigger,
        "--isolation",
        isolation,
        "--runner",
        runner,
    ]
    if runner_cmd:
        cmd.extend(["--runner-cmd", runner_cmd])
    if not auto_regen:
        cmd.append("--no-auto-regen")
    if not auto_blocks:
        cmd.append("--no-auto-blocks")
    if changed:
        cmd.extend(["--changed", *changed])
    env = dict(os.environ)
    env["DOCSYNC_REPO_ROOT"] = str(cfg.root)
    proc = subprocess.run(
        cmd,
        cwd=cfg.root,
        env=env,
        capture_output=True,
        text=True,
        timeout=180 if runner == "mock" else 1800,
    )
    # A run that fails verification exits 1 but still reports its result.
    for line in reversed(proc.stdout.splitlines()):
        if line.startswith("DOCSYNC_RESULT:"):
            return json.loads(line.removeprefix("DOCSYNC_RESULT:").strip())
    raise RuntimeError(f"worker exited {proc.returncode}: {(proc.stderr or proc.stdout).strip()[:400]}")


def _spawn_gap_worker(cfg: DocsConfig, trigger: str) -> dict[str, Any]:
    engine_dir = Path(__file__).resolve().parents[1]
    proc = subprocess.run(
        [sys.executable, str(engine_dir / "docsync"), "--config", str(cfg.config_path), "gaps", "--draft", "--trigger", trigger],
        cwd=cfg.root,
        env={**os.environ, "DOCSYNC_REPO_ROOT": str(cfg.root)},
        capture_output=True,
        text=True,
        timeout=1800,
    )
    for line in reversed(proc.stdout.splitlines()):
        if line.startswith("DOCSYNC_RESULT:"):
            return json.loads(line.removeprefix("DOCSYNC_RESULT:"))
    raise RuntimeError(f"gap search exited {proc.returncode}: {(proc.stderr or proc.stdout).strip()[-400:]}")


class DispatcherDaemon:
    """Runs file watcher, scheduled health audit, webhook HTTP API, and worker queue."""

    def __init__(
        self,
        cfg: DocsConfig,
        host: str = "127.0.0.1",
        port: int = 4321,
        interval: float = 5.0,
        audit_interval: float = 60.0,
        isolation: str = "stage",
        runner: str = "mock",
        runner_cmd: str | None = None,
        auto_regen: bool = True,
        auto_blocks: bool = True,
        token: str | None = None,
        run_initial: bool = True,
    ) -> None:
        self.cfg = cfg
        self.host = host
        self.port = port
        self.interval = max(0.25, interval)
        self.audit_interval = max(2.0, audit_interval)
        self.isolation = isolation
        self.runner = runner
        self.runner_cmd = runner_cmd
        self.auto_regen = auto_regen
        self.auto_blocks = auto_blocks
        self.token = token or os.environ.get("DOCSYNC_TOKEN") or ""
        self.run_initial = run_initial

        self.started_at = datetime.now(timezone.utc).isoformat(timespec="seconds")
        self.started_mono = time.monotonic()
        self.stop_event = threading.Event()
        self.run_lock = threading.Lock()
        self.busy = False
        self.cycle_count = 0
        self.last_trigger = ""
        self.last_run: dict[str, Any] | None = None
        self.last_error = ""
        self.panel = Panel(cfg)
        self.last_gaps: dict[str, Any] = {}
        self._last_hashes = self._snapshot()
        self._last_audit = time.monotonic()
        # A paid runner waits for edits to settle and leaves a gap between runs.
        paid = runner != "mock"
        self.settle = float(cfg.updates.get("settle_s", 120)) if paid else 0.0
        self.cooldown = float(cfg.updates.get("cooldown_s", 900)) if paid else 0.0
        self._last_paid = float("-inf")
        self._follow_up = False
        self._observed = self._last_hashes
        self._observed_at = self._dirty_since = time.monotonic()
        self.httpd: ThreadingHTTPServer | None = None

    def _snapshot(self) -> dict[str, str]:
        hashes = _snapshot_watched_hashes(self.cfg)
        if self.runner == "srn":
            hashes["(uncovered files)"] = fingerprint(self.cfg)
        return hashes

    def _reload_config(self) -> None:
        """Pick up docs.json edits, including pages added by approved drafts."""
        try:
            self.cfg = load_config(self.cfg.config_path, root=self.cfg.root)
        except (OSError, ValueError) as exc:
            self.last_error = f"docs.json not reloaded: {exc}"

    def _write_status(self) -> None:
        self.cfg.state_dir.mkdir(parents=True, exist_ok=True)
        payload = {
            "running": True,
            "pid": os.getpid(),
            "host": self.host,
            "port": self.port,
            "url": f"http://{self.host}:{self.port}/",
            "isolation": self.isolation,
            "runner": self.runner,
            "started_at": self.started_at,
            "uptime_s": round(time.monotonic() - self.started_mono, 1),
            "busy": self.busy,
            "cycle_count": self.cycle_count,
            "last_trigger": self.last_trigger,
            "last_run": self.last_run,
            "last_error": self.last_error,
        }
        _status_path(self.cfg).write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    def execute_cycle(self, trigger: str, changed: list[str] | None = None) -> dict[str, Any]:
        with self.run_lock:
            self._reload_config()
            self.busy = True
            self.last_trigger = trigger
            self._write_status()
            # Snapshot first, so edits made during the run trigger another one, and a
            # failing run waits for the next change or audit instead of looping.
            audit = trigger == "scheduled_audit"
            if not audit or self.runner == "mock":  # An audit must not use up a change waiting for the runner.
                self._last_hashes = self._snapshot()
            try:
                result = _spawn_worker_subprocess(
                    self.cfg,
                    trigger=trigger,
                    isolation=self.isolation,
                    # Audits check health on a timer; only real triggers spend a runner call.
                    runner="mock" if audit else self.runner,
                    runner_cmd=self.runner_cmd,
                    auto_regen=self.auto_regen,
                    auto_blocks=self.auto_blocks,
                    changed=changed,
                )
                self.last_run = result
                self.last_error = "" if result.get("verify_ok") else "; ".join(result.get("errors", []))
                self.cycle_count += 1
                if self.runner == "srn" and not audit:
                    self.last_gaps = _spawn_gap_worker(self.cfg, trigger)
                    if self.last_gaps["errors"]:
                        self.last_error = "; ".join(filter(None, [self.last_error, *self.last_gaps["errors"]]))
                return result
            except Exception as exc:
                self.last_error = str(exc)
                return {"verify_ok": False, "error": str(exc), "trigger": trigger}
            finally:
                self._last_audit = time.monotonic()
                if not audit:
                    self._last_paid = time.monotonic()
                    self._follow_up = self.runner != "mock" and (
                        self._unfinished()
                        or (bool(self.last_gaps.get("waiting")) and not self.last_gaps.get("blocked_on_review"))
                    )
                self.busy = False
                self._write_status()

    def review(self, run_id: str, decision: str, note: str = "") -> dict[str, Any] | None:
        """Record a review decision between runs, so neither rewrites the other's history."""
        with self.run_lock:
            if decision == "approved":
                updated = approve_run(self.cfg, run_id, note=note)
                self._reload_config()
                self._follow_up = self._follow_up or bool(self.last_gaps.get("waiting"))
                return updated
            run = next((r for r in load_runs(self.cfg, limit=0) if r.get("run_id") == run_id), None)
            if run is not None and run.get("review_status") != "pending":
                raise ProposalError(f"run is {run.get('review_status', 'none')}, not pending")
            self._follow_up = self._follow_up or bool(self.last_gaps.get("waiting"))
            return record_review_decision(self.cfg, run_id, decision, note=note)

    def _unfinished(self) -> bool:
        """Pages are still waiting: over this run's limit, or the runner call itself failed."""
        run = self.last_run or {}
        done = {*run.get("updated", []), *run.get("up_to_date", []), *run.get("rejected", []), *run.get("skipped", [])}
        return bool(run.get("deferred")) or run.get("runner_calls", 0) > len(done - set(run.get("skipped", [])))

    def _next_trigger(self, hashes: dict[str, str], now: float) -> tuple[str, list[str] | None] | None:
        """Decide whether this poll should start a run."""
        if hashes != self._observed:
            if self._observed == self._last_hashes:
                self._dirty_since = now
            self._observed, self._observed_at = hashes, now
        changed = sorted(k for k in hashes if hashes[k] != self._last_hashes.get(k))
        rested = now - self._last_paid >= self.cooldown
        if changed and rested:
            settled = now - self._observed_at >= self.settle
            if settled or now - self._dirty_since >= max(self.cooldown, self.settle):
                # A paid run plans from the ledger, so it also picks up earlier unfinished pages.
                return "file_watch", changed if self.runner == "mock" else None
        elif self._follow_up and rested:
            return "follow_up", None
        if now - self._last_audit >= self.audit_interval:
            return "scheduled_audit", None
        return None

    def _watch_loop(self) -> None:
        if self.run_initial and not self.stop_event.is_set():
            self.execute_cycle("startup")
        while not self.stop_event.wait(self.interval):
            try:
                due = self._next_trigger(self._snapshot(), time.monotonic())
                if due:
                    self.execute_cycle(due[0], changed=due[1])
            except Exception as exc:
                self.last_error = str(exc)
                self._write_status()

    def _make_handler(self):
        daemon = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:
                return

            def _send_json(self, code: int, data: Any) -> None:
                raw = json.dumps(data, ensure_ascii=False).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(raw)

            def _check_auth(self) -> bool:
                if not daemon.token:
                    return True
                auth = self.headers.get("Authorization", "")
                return auth == f"Bearer {daemon.token}"

            def _same_origin(self) -> bool:
                """Without a token, block other websites from driving this local server."""
                if daemon.token:
                    return True
                host = self.headers.get("Host", "")
                name = urlsplit(f"//{host}").hostname
                if daemon.host not in {"0.0.0.0", "::"} and name not in {daemon.host, "localhost", "127.0.0.1", "::1"}:
                    return False
                origin = self.headers.get("Origin")
                return origin is None or urlsplit(origin).netloc == host

            def do_GET(self) -> None:
                parsed = urlsplit(self.path)
                path = parsed.path

                if path == "/favicon.ico":
                    self.send_response(204)
                    self.end_headers()
                    return

                if path in {"/", "/viewer.html", "/index.html"}:
                    vpath = daemon.cfg.output_dir / "viewer.html"
                    if not vpath.exists():
                        self._send_json(404, {"error": "viewer.html not built yet"})
                        return
                    raw = vpath.read_bytes()
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(raw)))
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    self.wfile.write(raw)
                    return

                if path == "/api/status":
                    self._send_json(
                        200,
                        {
                            "running": True,
                            "pid": os.getpid(),
                            "host": daemon.host,
                            "port": daemon.port,
                            "isolation": daemon.isolation,
                            "runner": daemon.runner,
                            "started_at": daemon.started_at,
                            "uptime_s": round(time.monotonic() - daemon.started_mono, 1),
                            "busy": daemon.busy,
                            "cycle_count": daemon.cycle_count,
                            "last_trigger": daemon.last_trigger,
                            "last_run": daemon.last_run,
                            "last_error": daemon.last_error,
                            "memory": load_memory(daemon.cfg),
                        },
                    )
                    return

                if path == "/api/autopilot":
                    try:
                        self._send_json(200, daemon.panel.snapshot())
                    except PanelError as exc:
                        self._send_json(502, {"error": str(exc)})
                    return

                if path == "/api/runs":
                    self._send_json(200, {"runs": load_runs(daemon.cfg, limit=100), "pending": pending_runs(daemon.cfg), "memory": load_memory(daemon.cfg)})
                    return

                for name in ("facts", "plan", "verify", "gaps"):
                    if path == f"/api/{name}":
                        fpath = daemon.cfg.state_dir / f"{name}.json"
                        if fpath.exists():
                            self._send_json(200, json.loads(fpath.read_text(encoding="utf-8")))
                        else:
                            self._send_json(404, {"error": f"{name}.json missing"})
                        return

                self._send_json(404, {"error": "not found"})

            def do_POST(self) -> None:
                parsed = urlsplit(self.path)
                path = parsed.path
                qs = parse_qs(parsed.query)
                length = int(self.headers.get("Content-Length", "0") or 0)
                body_raw = self.rfile.read(length) if length else b"{}"
                try:
                    body = json.loads(body_raw.decode("utf-8")) if body_raw else {}
                except json.JSONDecodeError:
                    body = {}
                if not isinstance(body, dict):
                    body = {}
                if not self._same_origin():
                    self._send_json(403, {"error": "cross-origin request refused"})
                    return

                if path in {"/api/trigger", "/api/webhook"}:
                    if not self._check_auth():
                        self._send_json(401, {"error": "unauthorized"})
                        return
                    trigger = body.get("trigger") or ("webhook" if path == "/api/webhook" else "manual_api")
                    changed = body.get("changed") if isinstance(body.get("changed"), list) else None
                    wait = qs.get("wait", ["0"])[0] in {"1", "true", "yes"} or bool(body.get("wait"))
                    if wait:
                        res = daemon.execute_cycle(trigger, changed=changed)
                        self._send_json(200, {"ok": bool(res.get("verify_ok")), "run": res})
                    else:
                        threading.Thread(
                            target=daemon.execute_cycle,
                            args=(trigger, changed),
                            daemon=True,
                        ).start()
                        self._send_json(202, {"accepted": True, "trigger": trigger})
                    return

                if path.startswith("/api/autopilot/"):
                    if not self._check_auth():
                        self._send_json(401, {"error": "unauthorized"})
                        return
                    try:
                        self._send_json(200, {"message": daemon.panel.act(path.removeprefix("/api/autopilot/"), body)})
                    except PanelError as exc:
                        self._send_json(409, {"error": str(exc)})
                    return

                # Review approval/rejection endpoints (Mintlify PR accept-rate memory)
                parts = [p for p in path.split("/") if p]
                if len(parts) == 4 and parts[0] == "api" and parts[1] == "runs" and parts[3] in {"approve", "reject"}:
                    if not self._check_auth():
                        self._send_json(401, {"error": "unauthorized"})
                        return
                    run_id = parts[2]
                    decision = "approved" if parts[3] == "approve" else "rejected"
                    try:
                        updated = daemon.review(run_id, decision, note=str(body.get("note", "")))
                    except ProposalError as exc:
                        self._send_json(409, {"error": str(exc)})
                        return
                    if updated is None:
                        self._send_json(404, {"error": f"run not found: {run_id}"})
                        return
                    self._send_json(200, {"ok": True, "run": updated, "memory": load_memory(daemon.cfg)})
                    return

                self._send_json(404, {"error": "not found"})

        return Handler

    def serve_forever(self) -> int:
        self.cfg.state_dir.mkdir(parents=True, exist_ok=True)
        # Bind first: a busy port must not overwrite the running daemon's PID file.
        self.httpd = ThreadingHTTPServer((self.host, self.port), self._make_handler())
        _pid_path(self.cfg).write_text(str(os.getpid()) + "\n", encoding="utf-8")
        # Capture actual bound port when port=0 is passed by tests.
        self.port = int(self.httpd.server_address[1])
        self._write_status()

        def _handle_stop(signum: int, frame: Any) -> None:
            self.stop_event.set()
            if self.httpd is not None:
                threading.Thread(target=self.httpd.shutdown, daemon=True).start()

        signal.signal(signal.SIGTERM, _handle_stop)
        signal.signal(signal.SIGINT, _handle_stop)

        watcher = threading.Thread(target=self._watch_loop, daemon=True)
        watcher.start()
        print(
            f"docsync daemon listening on http://{self.host}:{self.port}/ "
            f"(pid={os.getpid()}, isolation={self.isolation}, runner={self.runner})",
            flush=True,
        )
        try:
            self.httpd.serve_forever(poll_interval=0.25)
        finally:
            self.stop_event.set()
            self.httpd.server_close()
            if _pid_path(self.cfg).exists():
                try:
                    if _pid_path(self.cfg).read_text().strip() == str(os.getpid()):
                        _pid_path(self.cfg).unlink()
                except OSError:
                    pass
            if _status_path(self.cfg).exists():
                try:
                    st = json.loads(_status_path(self.cfg).read_text(encoding="utf-8"))
                    st["running"] = False
                    st["pid"] = 0
                    _status_path(self.cfg).write_text(json.dumps(st, indent=2) + "\n", encoding="utf-8")
                except (OSError, json.JSONDecodeError):
                    pass
        return 0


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


def start_background_daemon(
    cfg: DocsConfig,
    host: str = "127.0.0.1",
    port: int = 4321,
    interval: float = 5.0,
    audit_interval: float = 60.0,
    isolation: str = "stage",
    runner: str = "mock",
    runner_cmd: str | None = None,
    auto_regen: bool = True,
    auto_blocks: bool = True,
    token: str | None = None,
) -> dict[str, Any]:
    """Launch docsync serve as a detached background OS process."""
    existing = get_daemon_status(cfg)
    if existing["running"]:
        return existing

    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    log_file = _log_path(cfg)
    engine_dir = Path(__file__).resolve().parents[1]
    cmd = [
        sys.executable,
        str(engine_dir / "docsync"),
        "--config",
        str(cfg.config_path),
        "serve",
        "--host",
        host,
        "--port",
        str(port),
        "--interval",
        str(interval),
        "--audit-interval",
        str(audit_interval),
        "--isolation",
        isolation,
        "--runner",
        runner,
    ]
    if runner_cmd:
        cmd.extend(["--runner-cmd", runner_cmd])
    if not auto_regen:
        cmd.append("--no-auto-regen")
    if not auto_blocks:
        cmd.append("--no-auto-blocks")
    if token:
        cmd.extend(["--token", token])

    env = dict(os.environ)
    env["DOCSYNC_REPO_ROOT"] = str(cfg.root)
    proc: subprocess.Popen[bytes] | None = None
    if not _start_as_user_service(cfg, cmd, env):
        with log_file.open("a", encoding="utf-8") as log_fh:
            proc = subprocess.Popen(
                cmd,
                cwd=cfg.root,
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=log_fh,
                stderr=log_fh,
                start_new_session=True,
            )
    # Wait for the daemon to report its listening port.
    for _ in range(50):
        st = get_daemon_status(cfg)
        if st["running"] and st["port"] == port:
            return st
        if proc is not None and proc.poll() is not None:
            break
        time.sleep(0.1)
    raise RuntimeError(f"daemon failed to start; check {log_file}")


def stop_background_daemon(cfg: DocsConfig) -> dict[str, Any]:
    st = get_daemon_status(cfg)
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


def trigger_daemon(
    host: str,
    port: int,
    trigger: str = "cli_trigger",
    wait: bool = True,
    token: str | None = None,
    changed: list[str] | None = None,
) -> dict[str, Any]:
    url = f"http://{host}:{port}/api/webhook" + ("?wait=1" if wait else "")
    payload: dict[str, Any] = {"trigger": trigger, "wait": wait}
    if changed:
        payload["changed"] = changed
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(
        url, data=json.dumps(payload).encode("utf-8"), headers=headers, method="POST"
    )
    with urllib.request.urlopen(req, timeout=1900) as resp:
        return json.loads(resp.read().decode("utf-8"))
