"""Offline unit tests for docs-engine (zero network / zero live model calls)."""
from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import unittest

ENGINE_ROOT = Path(__file__).resolve().parents[1]
if str(ENGINE_ROOT) not in sys.path:
    sys.path.insert(0, str(ENGINE_ROOT))

from docs_engine.config import load_config, validate_config_schema
from docs_engine.extract import extract_facts, write_facts
from docs_engine.graph import build_plan, load_ledger, save_ledger, seed_ledger_from_facts
from docs_engine.updater import find_unknown_tokens, run_sync
from docs_engine.verify import verify_all
from docs_engine.viewer import build_viewer


def _make_fixture(root: Path) -> Path:
    (root / "src/config").mkdir(parents=True)
    (root / "src/ui").mkdir(parents=True)
    (root / "src/tools").mkdir(parents=True)
    (root / "docs/content/docs").mkdir(parents=True)
    (root / "docs-engine").mkdir(parents=True)

    (root / "src/main.zig").write_text(
        """const usage =
    \\\\usage: srn [options]
    \\\\  srn help        Show help
    \\\\
    \\\\  --sandbox on|off   Enable sandbox
    \\\\  --model MODEL      Pick model
    \\\\
;
""",
        encoding="utf-8",
    )
    (root / "src/tools/modeling.zig").write_text(
        'pub const usage =\n    \\\\  srn3d build   Build model\n;\n',
        encoding="utf-8",
    )
    (root / "src/ui/interactive.zig").write_text(
        """const commands = [_]struct { action: Action, description: []const u8 }{
    .{ .action = .help, .description = "Show help" },
    .{ .action = .model, .description = "Pick a model" },
};
""",
        encoding="utf-8",
    )
    (root / "src/config/settings.zig").write_text(
        """pub const Key = enum {
    /// Active model name.
    model,
    /// Write sandbox toggle.
    sandbox,
    /// Unmentioned test key.
    extra_flag,

    pub fn parse() void {}
};
""",
        encoding="utf-8",
    )
    (root / "src/tools/sandbox.zig").write_text(
        'const x = "SAIREN_SANDBOX_ROOT";\n',
        encoding="utf-8",
    )

    (root / "docs/content/docs/meta.json").write_text(
        json.dumps(
            {
                "title": "Demo",
                "pages": ["---Start---", "index", "sandbox", "essay"],
            }
        ),
        encoding="utf-8",
    )
    (root / "docs/content/docs/index.mdx").write_text(
        '---\ntitle: "Demo"\ndescription: "Demo home."\n---\n\nUse `/help` and `/model` with `--sandbox`.\nSee [Sandbox](./sandbox.mdx#details).\n',
        encoding="utf-8",
    )
    (root / "docs/content/docs/sandbox.mdx").write_text(
        '---\ntitle: "Sandbox"\ndescription: "Sandbox guide."\n---\n\n## Details\n\nSandbox uses `SAIREN_SANDBOX_ROOT` and `sandbox`.\n',
        encoding="utf-8",
    )
    (root / "docs/content/docs/essay.mdx").write_text(
        '---\ntitle: "Essay"\ndescription: "Editorial essay."\n---\n\n## Notes\n\nHand-written essay.\n',
        encoding="utf-8",
    )

    cfg_path = root / "docs-engine/docs.json"
    cfg_path.write_text(
        json.dumps(
            {
                "name": "Demo",
                "tagline": "Test docs.",
                "backend": {
                    "type": "fumadocs",
                    "docs_dir": "docs",
                    "content_dir": "docs/content/docs",
                    "nav_file": "docs/content/docs/meta.json",
                    "site_output": "zig-out/docs",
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
                    "cli_usage": {
                        "main_path": "src/main.zig",
                        "modeling_path": "src/tools/modeling.zig",
                        "target_page": "index",
                    },
                    "slash_commands": {
                        "interactive_path": "src/ui/interactive.zig",
                        "typing_path": "src/ui/typing.zig",
                        "catalog_page": "index",
                    },
                    "settings_keys": {
                        "path": "src/config/settings.zig",
                        "target_page": "sandbox",
                    },
                    "env_vars": {
                        "root": "src",
                        "prefix": "SAIREN_",
                    },
                },
                "navigation": [
                    {"group": "Start", "pages": ["index", "sandbox", "essay"]}
                ],
                "pages": {
                    "index": {"mode": "generated", "sources": ["src/main.zig"]},
                    "sandbox": {"mode": "assisted", "sources": ["src/tools/sandbox.zig"]},
                    "essay": {"mode": "editorial", "sources": ["src/config/settings.zig"]},
                },
            }
        ),
        encoding="utf-8",
    )
    return cfg_path


class DocsEngineTests(unittest.TestCase):
    def test_extract_and_verify_clean_fixture(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = load_config(_make_fixture(root), root=root)
            self.assertEqual(validate_config_schema(cfg), [])

            facts = extract_facts(cfg)
            self.assertEqual(facts["summary"]["pages"], 3)
            self.assertEqual(facts["summary"]["cli_options"], 2)
            self.assertEqual(facts["summary"]["slash_commands"], 2)
            self.assertEqual(facts["summary"]["settings_keys"], 3)
            self.assertEqual(facts["summary"]["env_vars"], 1)
            self.assertEqual(facts["summary"]["env_vars_documented"], 1)

            report = verify_all(cfg, facts)
            self.assertTrue(report["ok"], report)
            self.assertEqual(report["counts"]["fail"], 0)

    def test_impact_graph_ledger_and_packets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = load_config(_make_fixture(root), root=root)
            facts = extract_facts(cfg)
            write_facts(cfg, facts)
            save_ledger(cfg, seed_ledger_from_facts(cfg, facts))

            # Modify sandbox source -> assisted packet; modify settings -> editorial flag.
            (root / "src/tools/sandbox.zig").write_text(
                'const x = "SAIREN_SANDBOX_ROOT";\nconst y = 2;\n', encoding="utf-8"
            )
            (root / "src/config/settings.zig").write_text(
                (root / "src/config/settings.zig").read_text(encoding="utf-8") + "// change\n",
                encoding="utf-8",
            )
            facts2 = extract_facts(cfg)
            plan = build_plan(cfg, facts2, explicit_changed=["src/tools/sandbox.zig"])
            self.assertEqual(plan["counts"]["impacted_assisted"], 1)
            self.assertEqual(plan["counts"]["stale_editorial"], 1)
            self.assertEqual(plan["counts"]["fresh"], 1)
            self.assertEqual(plan["counts"]["packets"], 2)

    def test_updater_guardrails_and_up_to_date_fast_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = load_config(_make_fixture(root), root=root)
            facts = extract_facts(cfg)
            save_ledger(cfg, seed_ledger_from_facts(cfg, facts))

            plan = build_plan(
                cfg,
                facts,
                explicit_changed=["src/tools/sandbox.zig", "src/config/settings.zig"],
            )

            # 1. Reject hallucinated flag
            def bad_runner(pkt, text):
                return {"status": "UPDATED", "reason": "bad", "content": text + "\nTry `--fake-flag`.\n"}

            res = run_sync(cfg, facts, plan, runner=bad_runner, apply=True)
            by_slug = {r.slug: r for r in res}
            self.assertEqual(by_slug["sandbox"].status, "rejected")
            self.assertEqual(by_slug["essay"].status, "skipped")
            self.assertNotIn("--fake-flag", (root / "docs/content/docs/sandbox.mdx").read_text())

            # 2. Accept grounded edit & write cleanly
            def good_runner(pkt, text):
                return {"status": "UPDATED", "reason": "clarify", "content": text + "\nUses `--sandbox`.\n"}

            res2 = run_sync(cfg, facts, plan, runner=good_runner, apply=True)
            by_slug2 = {r.slug: r for r in res2}
            self.assertEqual(by_slug2["sandbox"].status, "updated")
            self.assertTrue(by_slug2["sandbox"].written)
            self.assertIn("--sandbox", (root / "docs/content/docs/sandbox.mdx").read_text())

            # 3. UP_TO_DATE updates ledger without editing file
            res3 = run_sync(cfg, facts, plan, runner="mock", apply=True)
            by_slug3 = {r.slug: r for r in res3}
            self.assertEqual(by_slug3["sandbox"].status, "up_to_date")
            self.assertEqual(load_ledger(cfg)["pages"]["sandbox"]["last_status"], "up_to_date")

    def test_unknown_tokens_detection(self) -> None:
        facts = {"known_tokens": {"flags": ["--model"], "slash_commands": ["/help"]}}
        bad = find_unknown_tokens(
            "Use `--model`.",
            "Use `--model`, `--nope`, `/help`, `/ghost`.",
            facts,
        )
        self.assertEqual(bad["flags"], ["--nope"])
        self.assertEqual(bad["slash_commands"], ["/ghost"])

    def test_verify_catches_broken_links_and_orphans(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = load_config(_make_fixture(root), root=root)
            (root / "docs/content/docs/orphan.mdx").write_text(
                '---\ntitle: "Orphan"\ndescription: "Oops"\n---\n', encoding="utf-8"
            )
            (root / "docs/content/docs/sandbox.mdx").write_text(
                '---\ntitle: "Sandbox"\ndescription: "Broken"\n---\n\nSee [Missing](./nope.mdx) and [Old](foo.md).\n',
                encoding="utf-8",
            )
            facts = extract_facts(cfg)
            report = verify_all(cfg, facts)
            self.assertFalse(report["ok"])
            statuses = {c["id"]: c["status"] for c in report["checks"]}
            self.assertEqual(statuses["page_files"], "fail")
            self.assertEqual(statuses["legacy_links"], "fail")
            self.assertEqual(statuses["internal_links"], "fail")

    def test_viewer_generation_is_self_contained(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = load_config(_make_fixture(root), root=root)
            facts = extract_facts(cfg)
            plan = build_plan(cfg, facts, explicit_changed=["src/tools/sandbox.zig"])
            verify = verify_all(cfg, facts)
            out = build_viewer(cfg, facts, plan, verify)
            html = out.read_text(encoding="utf-8")
            self.assertIn("<!DOCTYPE html>", html)
            self.assertIn("viewer-data", html)
            self.assertIn("SAIREN_SANDBOX_ROOT", html)
            self.assertNotIn("https://cdn.", html)

    def test_real_repo_config_and_verify(self) -> None:
        repo_root = ENGINE_ROOT.parent
        cfg = load_config(ENGINE_ROOT / "docs.json", root=repo_root)
        facts = extract_facts(cfg)
        self.assertGreaterEqual(facts["summary"]["pages"], 30)
        self.assertGreaterEqual(facts["summary"]["slash_commands"], 20)
        report = verify_all(cfg, facts)
        self.assertTrue(report["ok"], report)


if __name__ == "__main__":
    unittest.main()
