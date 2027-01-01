"""Offline tests for separate daemon process, self-updating worker, rollback, worktree, and webhooks."""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import urllib.error
import urllib.request

ENGINE_ROOT = Path(__file__).resolve().parents[1]
if str(ENGINE_ROOT) not in sys.path:
    sys.path.insert(0, str(ENGINE_ROOT))

from docs_engine.ci import CiError, run_ci
from docs_engine.config import load_config
from docs_engine.daemon import (
    DispatcherDaemon,
    get_daemon_status,
    start_background_daemon,
    stop_background_daemon,
    trigger_daemon,
)
from docs_engine.gaps import find_uncovered, run_gap_cycle
from docs_engine.graph import load_ledger
from docs_engine.proposals import ProposalError
from docs_engine.worker import approve_run, load_memory, load_runs, record_review_decision, run_worker_cycle


def _git(cwd: Path, *args: str) -> None:
    env = dict(os.environ)
    env.setdefault("GIT_AUTHOR_NAME", "test")
    env.setdefault("GIT_AUTHOR_EMAIL", "test@local")
    env.setdefault("GIT_COMMITTER_NAME", "test")
    env.setdefault("GIT_COMMITTER_EMAIL", "test@local")
    subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True)


def _make_git_fixture(root: Path) -> Path:
    (root / "src/config").mkdir(parents=True)
    (root / "src/ui").mkdir(parents=True)
    (root / "docs/content/docs").mkdir(parents=True)
    (root / "docs/scripts").mkdir(parents=True)
    (root / "docs-engine").mkdir(parents=True)

    (root / "README.md").write_text("# Demo\n\nInitial readme text.\n", encoding="utf-8")
    (root / "src/main.zig").write_text(
        """const usage =
    \\\\usage: srn [options]
    \\\\  srn help        Show help
    \\\\
    \\\\  --sandbox on|off   Enable sandbox
    \\\\
;
""",
        encoding="utf-8",
    )
    (root / "src/ui/interactive.zig").write_text(
        """const commands = [_]struct { action: Action, description: []const u8 }{
    .{ .action = .help, .description = "Show help" },
};
""",
        encoding="utf-8",
    )
    (root / "src/config/settings.zig").write_text(
        """pub const Key = enum {
    /// Active model name.
    model,

    pub fn parse() void {}
};
""",
        encoding="utf-8",
    )
    (root / "docs/scripts/generate-references.py").write_text(
        textwrap.dedent(
            """\
            import argparse, pathlib
            ROOT = pathlib.Path(__file__).resolve().parents[2]
            INDEX = ROOT / "docs/content/docs/index.mdx"
            body = (ROOT / "README.md").read_text(encoding="utf-8").splitlines()
            content = '---\\ntitle: "Demo"\\ndescription: "Generated home."\\n---\\n\\n' + "\\n".join(body[1:]).strip() + "\\n"
            p = argparse.ArgumentParser()
            p.add_argument("--check", action="store_true")
            args = p.parse_args()
            if args.check:
                raise SystemExit(0 if (INDEX.exists() and INDEX.read_text(encoding="utf-8") == content) else 1)
            if not INDEX.exists() or INDEX.read_text(encoding="utf-8") != content:
                INDEX.write_text(content, encoding="utf-8")
                print("generated docs/content/docs/index.mdx")
            """
        ),
        encoding="utf-8",
    )
    (root / "docs/content/docs/meta.json").write_text(
        json.dumps({"title": "Demo", "pages": ["---Start---", "index", "settings"]}),
        encoding="utf-8",
    )
    (root / "docs/content/docs/index.mdx").write_text(
        '---\ntitle: "Demo"\ndescription: "Generated home."\n---\n\nInitial readme text.\n',
        encoding="utf-8",
    )
    (root / "docs/content/docs/settings.mdx").write_text(
        textwrap.dedent(
            """\
            ---
            title: "Settings"
            description: "Settings reference."
            ---

            Use `/help` with `--sandbox`.

            <!-- docs-engine:auto:settings -->
            - `stale` — outdated entry
            <!-- /docs-engine:auto:settings -->
            """
        ),
        encoding="utf-8",
    )

    cfg_path = root / "docs-engine/docs.json"
    cfg_path.write_text(
        json.dumps(
            {
                "name": "Demo",
                "tagline": "Self-updating test docs.",
                "backend": {
                    "type": "fumadocs",
                    "docs_dir": "docs",
                    "content_dir": "docs/content/docs",
                    "nav_file": "docs/content/docs/meta.json",
                    "site_output": "zig-out/docs",
                    "generator_script": "docs/scripts/generate-references.py",
                },
                "state_dir": "docs-engine/.state",
                "output_dir": "docs-engine/out",
                "policy": {
                    "max_packet_diff_lines": 80,
                    "deny_unknown_tokens": True,
                    "require_up_to_date_marker": True,
                    "ignore_globs": ["tests/**"],
                },
                "extractors": {
                    "cli_usage": {"main_path": "src/main.zig", "modeling_path": "src/main.zig", "target_page": "index"},
                    "slash_commands": {"interactive_path": "src/ui/interactive.zig", "typing_path": "src/ui/interactive.zig", "catalog_page": "settings"},
                    "settings_keys": {"path": "src/config/settings.zig", "target_page": "settings"},
                    "env_vars": {"root": "src", "prefix": "SAIREN_"},
                },
                "navigation": [{"group": "Start", "pages": ["index", "settings"]}],
                "pages": {
                    "index": {"mode": "generated", "sources": ["README.md"]},
                    "settings": {"mode": "assisted", "sources": ["src/config/settings.zig"]},
                },
            }
        ),
        encoding="utf-8",
    )

    _git(root, "init", "-b", "main")
    _git(root, "add", "-A")
    _git(root, "commit", "-m", "initial")
    return cfg_path


class DaemonAndWorkerTests(unittest.TestCase):
    def test_inplace_auto_regen_and_auto_blocks_self_update(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = load_config(_make_git_fixture(root), root=root)

            # Change README and settings.zig — worker should self-update BOTH index.mdx and settings.mdx.
            (root / "README.md").write_text("# Demo\n\nUpdated readme text!\n", encoding="utf-8")
            (root / "src/config/settings.zig").write_text(
                """pub const Key = enum {
    /// Active model name.
    model,
    /// Theme palette.
    theme,

    pub fn parse() void {}
};
""",
                encoding="utf-8",
            )
            record = run_worker_cycle(cfg, trigger="unit_test", isolation="inplace", runner="mock")
            self.assertTrue(record["verify_ok"], record)
            self.assertIn("docs/content/docs/index.mdx", record["regenerated"])
            self.assertIn("Updated readme text!", (root / "docs/content/docs/index.mdx").read_text())
            settings_after = (root / "docs/content/docs/settings.mdx").read_text()
            self.assertIn("`theme` — Theme palette.", settings_after)
            self.assertNotIn("outdated entry", settings_after)
            self.assertEqual(record["review_status"], "auto_applied")
            self.assertEqual(load_memory(cfg)["total_runs"], 1)

    def test_inplace_rollback_when_updater_breaks_verification(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = load_config(_make_git_fixture(root), root=root)
            orig_settings = (root / "docs/content/docs/settings.mdx").read_text()

            # External command runner injects a broken legacy link that fails verify_all.
            bad_runner_script = root / "bad_runner.py"
            bad_runner_script.write_text(
                "import json, sys\n"
                "d = json.load(sys.stdin)\n"
                "print(json.dumps({'status': 'UPDATED', 'reason': 'break link', 'content': d['current_mdx'] + '\\nSee [broken](old.md).\\n'}))\n",
                encoding="utf-8",
            )
            (root / "src/config/settings.zig").write_text(
                (root / "src/config/settings.zig").read_text() + "\n// bump\n", encoding="utf-8"
            )
            record = run_worker_cycle(
                cfg,
                trigger="rollback_test",
                isolation="inplace",
                runner="command",
                runner_cmd=[sys.executable, str(bad_runner_script)],
                auto_blocks=False,
            )
            self.assertEqual(record["rejected"], ["settings"], record)
            self.assertEqual(record["files"], [])
            self.assertEqual((root / "docs/content/docs/settings.mdx").read_text(), orig_settings)

    def test_worktree_isolation_commits_on_branch_leaving_main_clean(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = load_config(_make_git_fixture(root), root=root)
            orig_settings = (root / "docs/content/docs/settings.mdx").read_text()

            # Commit source change on main so worktree sees it from HEAD.
            (root / "src/config/settings.zig").write_text(
                """pub const Key = enum {
    /// Active model name.
    model,
    /// Worktree key.
    wt_key,

    pub fn parse() void {}
};
""",
                encoding="utf-8",
            )
            _git(root, "add", "src/config/settings.zig")
            _git(root, "commit", "-m", "add wt_key")

            record = run_worker_cycle(cfg, trigger="wt_test", isolation="worktree", runner="mock")
            self.assertTrue(record["verify_ok"], record)
            self.assertTrue(record["branch"].startswith("docsync/"), record)
            self.assertTrue(record["commit_sha"], record)
            # Main working tree untouched!
            self.assertEqual((root / "docs/content/docs/settings.mdx").read_text(), orig_settings)
            # Branch contains the self-updated doc!
            show = subprocess.run(
                ["git", "show", f"{record['branch']}:docs/content/docs/settings.mdx"],
                cwd=root,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("wt-key", show.stdout)

    def test_detached_daemon_webhook_separate_worker_pid_and_review(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg_path = _make_git_fixture(root)
            cfg = load_config(cfg_path, root=root)

            # Start detached background OS process on an ephemeral port? Wait: pass a free port cleanly.
            import socket
            with socket.socket() as s:
                s.bind(("127.0.0.1", 0))
                free_port = s.getsockname()[1]

            # Launch with token auth and stage isolation.
            st = start_background_daemon(
                cfg,
                host="127.0.0.1",
                port=free_port,
                interval=30.0,
                audit_interval=120.0,
                isolation="stage",
                runner="mock",
                token="secret-tok",
            )
            try:
                self.assertTrue(st["running"])
                daemon_pid = st["pid"]
                self.assertNotEqual(daemon_pid, os.getpid())

                # Wait for initial startup run to finish (worker spawns as a 3rd PID!).
                deadline = time.monotonic() + 15.0
                while time.monotonic() < deadline:
                    runs = load_runs(cfg)
                    if runs:
                        break
                    time.sleep(0.15)
                runs = load_runs(cfg)
                self.assertGreaterEqual(len(runs), 1)
                self.assertNotEqual(runs[0]["pid"], daemon_pid)
                self.assertNotEqual(runs[0]["pid"], os.getpid())

                # Unauthorized webhook must fail with 401.
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    trigger_daemon("127.0.0.1", free_port, trigger="bad", token="wrong")
                self.assertEqual(ctx.exception.code, 401)

                # Authorized webhook succeeds and produces a staged self-update run!
                resp = trigger_daemon("127.0.0.1", free_port, trigger="ci_push", wait=True, token="secret-tok")
                self.assertTrue(resp["ok"], resp)
                run_id = resp["run"]["run_id"]
                self.assertEqual(resp["run"]["review_status"], "pending")

                # Approve staged run via HTTP API -> shared memory tracks accept_rate = 1.0!
                req = urllib.request.Request(
                    f"http://127.0.0.1:{free_port}/api/runs/{run_id}/approve",
                    data=b"{}",
                    headers={"Authorization": "Bearer secret-tok", "Content-Type": "application/json"},
                    method="POST",
                )
                with urllib.request.urlopen(req, timeout=10) as r:
                    approved = json.loads(r.read().decode("utf-8"))
                self.assertEqual(approved["run"]["review_status"], "approved")
                self.assertEqual(approved["memory"]["review"]["accept_rate"], 1.0)

                # Live viewer served over HTTP.
                with urllib.request.urlopen(f"http://127.0.0.1:{free_port}/", timeout=10) as r:
                    html = r.read().decode("utf-8")
                self.assertIn("Shared memory audit trail", html)
                self.assertIn(run_id, html)
            finally:
                stop_res = stop_background_daemon(cfg)
                self.assertTrue(stop_res["stopped"], stop_res)
                self.assertFalse(get_daemon_status(cfg)["running"])


class RepoFixture(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.cfg = load_config(_make_git_fixture(self.root), root=self.root)
        self.page = self.root / "docs/content/docs/settings.mdx"
        self.calls = self.root / "calls"

    def _runner(self, addition: str) -> list[str]:
        script = self.root / "runner.py"
        script.write_text(
            "import json, sys\n"
            "d = json.load(sys.stdin)\n"
            f"open({str(self.calls)!r}, 'a').write('x')\n"
            f"print(json.dumps({{'status': 'UPDATED', 'content': d['current_mdx'] + {addition!r}}}))\n",
            encoding="utf-8",
        )
        return [sys.executable, str(script)]

    def _touch_source(self) -> None:
        src = self.root / "src/config/settings.zig"
        src.write_text(src.read_text() + "// bump\n", encoding="utf-8")


class ReviewLoopTests(RepoFixture):
    def test_approve_applies_auto_blocks_and_runner_edit_together(self) -> None:
        original = self.page.read_text()
        self._touch_source()
        rec = run_worker_cycle(self.cfg, runner="command", runner_cmd=self._runner("\nNew prose.\n"))
        self.assertEqual(rec["review_status"], "pending", rec)
        self.assertEqual(self.calls.read_text(), "x")
        self.assertEqual(self.page.read_text(), original)

        approved = approve_run(self.cfg, rec["run_id"])
        self.assertEqual(approved["review_status"], "approved")
        self.assertIn("New prose.", self.page.read_text())
        self.assertNotIn("outdated entry", self.page.read_text())
        # Reviewed at this content: an unchanged source isn't sent to the runner again.
        run_worker_cycle(self.cfg, runner="command", runner_cmd=self._runner("\nAgain.\n"))
        self.assertEqual(self.calls.read_text(), "x")
        with self.assertRaises(ProposalError):
            approve_run(self.cfg, rec["run_id"])

    def test_approve_refuses_to_overwrite_newer_edits(self) -> None:
        rec = run_worker_cycle(self.cfg)
        edited = self.page.read_text() + "\nHand edit.\n"
        self.page.write_text(edited, encoding="utf-8")
        with self.assertRaisesRegex(ProposalError, "changed since"):
            approve_run(self.cfg, rec["run_id"])
        self.assertEqual(self.page.read_text(), edited)
        self.assertEqual(load_runs(self.cfg)[0]["review_status"], "pending")

    def test_broken_proposal_never_reaches_review_or_ledger(self) -> None:
        for isolation in ("stage", "inplace"):
            with self.subTest(isolation):
                self._touch_source()
                original = self.page.read_text()
                rec = run_worker_cycle(
                    self.cfg, isolation=isolation, auto_blocks=False, runner="command", runner_cmd=self._runner("\n[x](old.md)\n")
                )
                self.assertEqual(rec["rejected"], ["settings"])
                self.assertIn("Legacy .md links", rec["errors"][0])
                self.assertNotIn("old.md", rec["diff_preview"])
                self.assertEqual(self.page.read_text(), original)
                self.assertNotIn("settings", load_ledger(self.cfg)["pages"])

    def test_generated_drift_is_staged_and_approved(self) -> None:
        index = self.root / "docs/content/docs/index.mdx"
        (self.root / "README.md").write_text("# Demo\n\nFresh text.\n", encoding="utf-8")
        rec = run_worker_cycle(self.cfg)
        self.assertTrue(rec["verify_ok"], rec)
        self.assertNotIn("Fresh text.", index.read_text())
        approve_run(self.cfg, rec["run_id"])
        self.assertIn("Fresh text.", index.read_text())

    def test_repeat_proposals_supersede_and_rejections_stick(self) -> None:
        first = run_worker_cycle(self.cfg)
        audit = run_worker_cycle(self.cfg, trigger="scheduled_audit")
        self.assertEqual(audit["review_status"], "none")
        second = run_worker_cycle(self.cfg)
        status = {r["run_id"]: r["review_status"] for r in load_runs(self.cfg)}
        self.assertEqual(status[first["run_id"]], "superseded")
        self.assertEqual(status[second["run_id"]], "pending")
        record_review_decision(self.cfg, second["run_id"], "rejected")
        self.assertEqual(run_worker_cycle(self.cfg)["review_status"], "none")

    def test_failed_run_is_reported_and_does_not_loop(self) -> None:
        self.page.write_text(self.page.read_text() + "\n[x](old.md)\n", encoding="utf-8")
        daemon = DispatcherDaemon(self.cfg)
        self._touch_source()
        before = daemon._last_hashes
        res = daemon.execute_cycle("file_watch", ["src/config/settings.zig"])
        self.assertFalse(res["verify_ok"])
        self.assertTrue(res["run_id"])
        self.assertIn("Legacy .md links", daemon.last_error)
        self.assertNotEqual(daemon._last_hashes, before)

    def test_other_websites_cannot_post(self) -> None:
        from http.server import ThreadingHTTPServer

        daemon = DispatcherDaemon(self.cfg)
        server = ThreadingHTTPServer(("127.0.0.1", 0), daemon._make_handler())
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        url = f"http://127.0.0.1:{server.server_address[1]}"

        def status(headers: dict[str, str]) -> int:
            req = urllib.request.Request(url + "/api/runs/none/approve", data=b"[]", headers=headers, method="POST")
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(req, timeout=10)
            with ctx.exception as err:
                return err.code

        self.assertEqual(status({"Origin": "https://evil.example"}), 403)
        self.assertEqual(status({"Host": "evil.example"}), 403)
        self.assertEqual(status({"Origin": url}), 404)


class SrnFixture(RepoFixture):
    """A fake srn on PATH."""

    def setUp(self) -> None:
        super().setUp()
        (self.root / "bin").mkdir()
        old = os.environ["PATH"]
        os.environ["PATH"] = f"{self.root / 'bin'}:{old}"
        self.addCleanup(os.environ.__setitem__, "PATH", old)

    def _srn(self, reply: object, code: int = 0) -> None:
        fake = self.root / "bin/srn"
        fake.write_text(
            f"#!{sys.executable}\nimport sys\n"
            f"open({str(self.calls)!r}, 'a').write(sys.stdin.read() + '\\x00')\n"
            f"print({json.dumps(reply)!r})\nsys.exit({code})\n",
            encoding="utf-8",
        )
        fake.chmod(0o755)

    def _edit(self, new: str) -> dict:
        return {"status": "UPDATED", "edits": [{"old": "Use `/help` with", "new": new}]}

    def _run(self, **kw) -> dict:
        return run_worker_cycle(self.cfg, isolation="inplace", runner="srn", **kw)

    def _call_count(self) -> int:
        return self.calls.read_text().count("\0") if self.calls.exists() else 0


class AutoUpdateTests(SrnFixture):
    def test_srn_edit_lands_once(self) -> None:
        self._touch_source()
        self._srn(self._edit("Run `/help` with"))
        rec = self._run()
        self.assertEqual(rec["review_status"], "auto_applied", rec)
        self.assertIn("Run `/help` with", self.page.read_text())
        self.assertIn("// bump", self.calls.read_text())
        self._run()
        self.assertEqual(self._call_count(), 1)

    def test_bad_edits_are_dropped_then_given_up(self) -> None:
        self._touch_source()
        for reply in (self._edit("Set `SAIREN_MADE_UP` and use `/help` with"), {"status": "UPDATED", "edits": [{"old": "absent", "new": "x"}]}):
            self._srn(reply)
            rec = self._run()
            self.assertEqual(rec["rejected"], ["settings"], rec)
            self.assertNotIn("SAIREN_MADE_UP", self.page.read_text())
            # Deterministic updates still land beside a refused model edit.
            self.assertNotIn("outdated entry", self.page.read_text())
        self._run()
        self.assertEqual(self._call_count(), 2)

    def test_committed_change_is_still_seen(self) -> None:
        self._srn({"status": "UP_TO_DATE"})
        self._run()
        self.assertEqual(self._call_count(), 0)
        self._touch_source()
        _git(self.root, "add", "src")
        _git(self.root, "commit", "-m", "bump")
        self._run()
        self.assertEqual(self._call_count(), 1)
        self.assertIn("+// bump", self.calls.read_text())

    def test_daily_limit_defers(self) -> None:
        self.cfg.raw["updates"] = {"max_pages_per_day": 0}
        self._touch_source()
        self._srn({"status": "UP_TO_DATE"})
        rec = self._run()
        self.assertEqual((rec["deferred"], self._call_count()), (["settings"], 0))

    def test_mdx_comment_auto_blocks(self) -> None:
        text = self.page.read_text().replace("<!--", "{/*").replace("-->", "*/}")
        self.page.write_text(text, encoding="utf-8")
        run_worker_cycle(self.cfg, isolation="inplace")
        self.assertNotIn("outdated entry", self.page.read_text())

    def test_paid_runs_wait_for_edits_to_settle(self) -> None:
        self.cfg.raw["updates"] = {"settle_s": 60, "cooldown_s": 600}
        d = DispatcherDaemon(self.cfg, runner="srn", audit_interval=10**9)
        now, base = d._last_audit, d._last_hashes
        a, b = {**base, "README.md": "a"}, {**base, "README.md": "b"}
        self.assertIsNone(d._next_trigger(a, now + 1))
        self.assertIsNone(d._next_trigger(b, now + 50))
        self.assertIsNone(d._next_trigger(b, now + 100))
        self.assertEqual(d._next_trigger(b, now + 111), ("file_watch", None))
        d._last_paid = now + 100
        self.assertIsNone(d._next_trigger(b, now + 200))
        self.assertEqual(d._next_trigger(b, now + 701), ("file_watch", None))


class GapTests(SrnFixture):
    """Drafts for source that no page covers."""

    def setUp(self) -> None:
        super().setUp()
        self.cfg.raw["extractors"]["gaps"] = {"roots": ["src"], "ignore": ["src/main.zig", "src/ui/*"]}
        self.cfg.config_path.write_text(json.dumps(self.cfg.raw, indent=2), encoding="utf-8")
        (self.root / "src/export.zig").write_text(
            '//! Saves a session as a web page.\nconst usage =\n    \\\\usage: srn export [--open]\n;\n', encoding="utf-8"
        )

    def _replies(self, files: list[dict], draft: dict) -> None:
        fake = self.root / "bin/srn"
        fake.write_text(
            f"#!{sys.executable}\nimport sys\ntext = sys.stdin.read()\n"
            f"open({str(self.calls)!r}, 'a').write(text + '\\x00')\n"
            f"print({json.dumps({'files': files})!r} if '<files>' in text else {json.dumps(draft)!r})\n",
            encoding="utf-8",
        )
        fake.chmod(0o755)

    def _new_page(self, body: str = "## Use\n\nRun `srn export --open`.") -> dict:
        return {"status": "NEW_PAGE", "title": "Export", "description": "Save a session.", "group": "Start", "body": body}

    SORTED_NEW = [{"path": "src/export.zig", "verdict": "user", "new_page": "export"}]

    def _pending(self) -> list[dict]:
        return [r for r in load_runs(self.cfg) if r["review_status"] == "pending"]

    def test_untracked_feature_becomes_a_page_on_approval(self) -> None:
        self._replies(self.SORTED_NEW, self._new_page())
        result = run_gap_cycle(self.cfg)
        self.assertEqual(result["staged"], ["New page: Export"], result)
        page = self.root / "docs/content/docs/export.mdx"
        self.assertFalse(page.exists())
        self.assertNotIn("export", self.cfg.config_path.read_text())

        first = self._pending()[0]["run_id"]
        run_gap_cycle(self.cfg, topic="export")
        self.assertEqual(len(self._pending()), 1)
        self.assertNotEqual(self._pending()[0]["run_id"], first)
        approve_run(self.cfg, self._pending()[0]["run_id"])
        self.assertIn("srn export --open", page.read_text())
        cfg = load_config(self.cfg.config_path, root=self.root)
        self.assertEqual(cfg.pages["export"]["sources"], ["src/export.zig"])
        self.assertIn("export", json.loads(cfg.nav_file.read_text())["pages"])
        self.assertEqual(find_uncovered(cfg), {})
        # The new page starts reviewed, so it isn't sent to the runner again.
        calls = self._call_count()
        rec = run_worker_cycle(cfg, isolation="inplace", runner="srn")
        self.assertTrue(rec["verify_ok"], rec)
        self.assertNotIn("export", rec["up_to_date"] + rec["updated"])
        self.assertEqual(self._call_count(), calls)

    def test_internal_and_rejected_files_are_not_asked_about_again(self) -> None:
        self._replies([{"path": "src/export.zig", "verdict": "internal"}], {})
        self.assertEqual(run_gap_cycle(self.cfg)["staged"], [])
        run_gap_cycle(self.cfg)
        self.assertEqual(self._call_count(), 1)
        # A new description makes it a new question.
        src = self.root / "src/export.zig"
        src.write_text("//! Now with PDF.\n" + src.read_text(), encoding="utf-8")
        self._replies(self.SORTED_NEW, self._new_page())
        run_gap_cycle(self.cfg)
        record_review_decision(self.cfg, self._pending()[0]["run_id"], "rejected")
        calls = self._call_count()
        self.assertEqual(run_gap_cycle(self.cfg)["staged"], [])
        self.assertEqual(self._call_count(), calls)

    def test_section_draft_survives_other_edits_and_refuses_lost_ones(self) -> None:
        edit = {"status": "UPDATED", "edits": [{"old": "Use `/help` with", "new": "Run `srn export`.\n\nUse `/help` with"}]}
        self._replies([{"path": "src/export.zig", "verdict": "user", "page": "settings"}], edit)
        run_gap_cycle(self.cfg)
        run_id = self._pending()[0]["run_id"]
        original = self.page.read_text()
        self.page.write_text(original.replace("Use `/help`", "Try `/help`"), encoding="utf-8")
        config = self.cfg.config_path.read_text()
        with self.assertRaisesRegex(ProposalError, "changed too much"):
            approve_run(self.cfg, run_id)
        self.assertEqual(self.cfg.config_path.read_text(), config)
        self.page.write_text(original + "\nAdded meanwhile.\n", encoding="utf-8")
        approve_run(self.cfg, run_id)
        text = self.page.read_text()
        self.assertIn("Run `srn export`.", text)
        self.assertIn("Added meanwhile.", text)

    def test_invented_flags_are_not_staged(self) -> None:
        self._replies(self.SORTED_NEW, self._new_page("Run it with `--format`."))
        result = run_gap_cycle(self.cfg)
        self.assertEqual((result["staged"], self._pending()), ([], []))
        self.assertIn("--format", result["errors"][0])

    def test_waiting_drafts_are_capped(self) -> None:
        self.cfg.raw["updates"] = {"max_waiting_drafts": 0}
        self._replies(self.SORTED_NEW, self._new_page())
        result = run_gap_cycle(self.cfg)
        self.assertEqual((result["staged"], result["waiting"], result["blocked_on_review"]), ([], ["export"], True))

    def test_bound_directory_shows_untracked_files_in_the_diff(self) -> None:
        self.cfg.raw["pages"]["settings"]["sources"].append("src/mcp")
        (self.root / "src/mcp").mkdir()
        (self.root / "src/mcp/serve.zig").write_text("//! brand new\n", encoding="utf-8")
        self._srn({"status": "UP_TO_DATE"})
        self._run()
        self.assertIn("+//! brand new", self.calls.read_text())

    def test_ci_updates_pages_and_adds_new_ones(self) -> None:
        # An uncovered file from before the base is backlog, not this push's business.
        (self.root / "src/old.zig").write_text("//! Old backlog.\n", encoding="utf-8")
        export = self.root / "src/export.zig"
        text = export.read_text()
        export.unlink()
        _git(self.root, "add", "-A")
        _git(self.root, "commit", "-m", "base")
        export.write_text(text, encoding="utf-8")
        self._touch_source()
        _git(self.root, "add", "-A")
        _git(self.root, "commit", "-m", "feature")
        fake = self.root / "bin/srn"
        fake.write_text(
            f"#!{sys.executable}\nimport sys\ntext = sys.stdin.read()\n"
            f"open({str(self.calls)!r}, 'a').write(text + '\\x00')\n"
            f"print({json.dumps({'files': self.SORTED_NEW})!r} if '<files>' in text else "
            f"{json.dumps({**self._edit('Run `/help` with'), 'reason': 'see @someone [x](http://evil)'})!r} if '<source_diff>' in text else "
            f"{json.dumps(self._new_page())!r})\n",
            encoding="utf-8",
        )
        fake.chmod(0o755)
        body = run_ci(self.cfg, "HEAD~1")
        self.assertIn("Run `/help` with", self.page.read_text())
        self.assertIn("srn export", (self.root / "docs/content/docs/export.mdx").read_text())
        self.assertIn("New page: Export", body)
        self.assertNotIn("@someone", body)
        self.assertNotIn("http://evil", body)
        self.assertNotIn("old.zig", self.calls.read_text())

    def test_ci_refuses_to_publish_when_calls_fail(self) -> None:
        self._touch_source()
        _git(self.root, "add", "-A")
        _git(self.root, "commit", "-m", "feature")
        self._srn({}, code=1)
        with self.assertRaises(CiError):
            run_ci(self.cfg, "HEAD~1")


if __name__ == "__main__":
    unittest.main()
