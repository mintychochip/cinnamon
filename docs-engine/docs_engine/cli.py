"""Command-line interface for docs-engine (docsync)."""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shlex
import sys

from .ci import CiError, run_ci
from .config import load_config
from .daemon import (
    DispatcherDaemon,
    _log_path,
    get_daemon_status,
    start_background_daemon,
    stop_background_daemon,
    trigger_daemon,
)
from .extract import extract_facts, write_facts
from .gaps import find_uncovered, load_gaps, run_gap_cycle
from .graph import build_plan, save_ledger, seed_ledger_from_facts
from .updater import run_sync
from .verify import verify_all
from .viewer import build_viewer
from .worker import load_memory, load_runs, run_worker_cycle


def _default_config() -> Path:
    return Path(__file__).resolve().parents[1] / "docs.json"


def _load_or_extract_facts(cfg, force: bool = False):
    f_path = cfg.state_dir / "facts.json"
    if not force and f_path.exists():
        return json.loads(f_path.read_text(encoding="utf-8"))
    facts = extract_facts(cfg)
    write_facts(cfg, facts)
    return facts


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="docsync",
        description="Self-maintaining documentation engine for Sairen docs.",
    )
    parser.add_argument(
        "--config",
        type=Path,
        default=_default_config(),
        help="Path to docs.json",
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("facts", help="Extract normalized facts.json IR from source code")
    sub.add_parser("seed", help="Seed freshness ledger from current source & docs state")

    p_plan = sub.add_parser("plan", help="Compute impact graph & maintenance packets")
    p_plan.add_argument("--base", help="Git base ref for diff (default: HEAD working tree)")
    p_plan.add_argument("--changed", nargs="*", help="Explicit changed file paths (overrides git diff)")

    p_sync = sub.add_parser("sync", help="Run updater on maintenance packets with guardrails")
    p_sync.add_argument("--runner", choices=("mock", "srn", "command", "openai"), default="mock")
    p_sync.add_argument("--runner-cmd", help="Command string when --runner=command")
    p_sync.add_argument("--apply", action="store_true", help="Write approved edits and update ledger")
    p_sync.add_argument("--base", help="Git base ref for diff")
    p_sync.add_argument("--changed", nargs="*", help="Explicit changed file paths")

    sub.add_parser("verify", help="Run deterministic verification gate and emit verify.json")

    p_viewer = sub.add_parser("viewer", help="Build standalone HTML viewer")
    p_viewer.add_argument("--out", type=Path, help="Output HTML file path")

    p_build = sub.add_parser("build", help="Run facts + plan + verify + viewer end-to-end")
    p_build.add_argument("--base", help="Git base ref for diff")
    p_build.add_argument("--changed", nargs="*", help="Explicit changed file paths")

    # Isolated runner worker (Mintlify Runner Agent Worker)
    p_worker = sub.add_parser("worker-run", help="Run one isolated self-updating documentation cycle")
    p_worker.add_argument("--trigger", default="manual")
    p_worker.add_argument("--isolation", choices=("stage", "inplace", "worktree"), default="stage")
    p_worker.add_argument("--runner", choices=("mock", "srn", "command", "openai"), default="mock")
    p_worker.add_argument("--runner-cmd", help="Command string when --runner=command")
    p_worker.add_argument("--no-auto-regen", action="store_true")
    p_worker.add_argument("--no-auto-blocks", action="store_true")
    p_worker.add_argument("--base", help="Git base ref for diff")
    p_worker.add_argument("--changed", nargs="*", help="Explicit changed file paths")
    p_worker.add_argument("--no-viewer", action="store_true")

    p_gaps = sub.add_parser("gaps", help="List source files no page covers, or draft docs for them")
    p_gaps.add_argument("--draft", action="store_true", help="Sort new files with srn and stage drafts for review")
    p_gaps.add_argument("--topic", metavar="PAGE", help="With --draft, redo only this page's draft")
    p_gaps.add_argument("--trigger", default="gaps")

    p_ci = sub.add_parser("ci", help="Update docs for BASE...HEAD in a clean checkout and write a pull request body")
    p_ci.add_argument("--base", required=True, help="Last commit whose source changes are already handled")
    p_ci.add_argument("--provider", default="", help="srn provider (default: docs.json)")
    p_ci.add_argument("--model", default="", help="srn model for --provider")
    p_ci.add_argument("--body", type=Path, required=True, help="Where to write the pull request body")

    # Foreground dispatcher + webhook HTTP server
    p_serve = sub.add_parser("serve", help="Run foreground watcher, webhook API, and live viewer server")
    p_serve.add_argument("--host", default="127.0.0.1")
    p_serve.add_argument("--port", type=int, default=4321)
    p_serve.add_argument("--interval", type=float, default=5.0, help="File watch poll interval in seconds")
    p_serve.add_argument("--audit-interval", type=float, default=60.0, help="Scheduled health audit interval in seconds")
    p_serve.add_argument("--isolation", choices=("stage", "inplace", "worktree"), default="stage")
    p_serve.add_argument("--runner", choices=("mock", "srn", "command", "openai"), default="mock")
    p_serve.add_argument("--runner-cmd", help="Command string when --runner=command")
    p_serve.add_argument("--no-auto-regen", action="store_true")
    p_serve.add_argument("--no-auto-blocks", action="store_true")
    p_serve.add_argument("--token", help="Optional Bearer token for webhook/trigger endpoints")
    p_serve.add_argument("--no-initial-run", action="store_true")

    # Detached background OS process manager
    p_daemon = sub.add_parser("daemon", help="Manage detached background docs-engine process")
    p_daemon.add_argument("action", choices=("start", "stop", "status", "logs"))
    p_daemon.add_argument("--host", default="127.0.0.1")
    p_daemon.add_argument("--port", type=int, default=4321)
    p_daemon.add_argument("--interval", type=float, default=5.0)
    p_daemon.add_argument("--audit-interval", type=float, default=60.0)
    p_daemon.add_argument("--isolation", choices=("stage", "inplace", "worktree"), default="stage")
    p_daemon.add_argument("--runner", choices=("mock", "srn", "command", "openai"), default="mock")
    p_daemon.add_argument("--runner-cmd", help="Command string when --runner=command")
    p_daemon.add_argument("--no-auto-regen", action="store_true")
    p_daemon.add_argument("--no-auto-blocks", action="store_true")
    p_daemon.add_argument("--token", help="Optional Bearer token for webhook/trigger endpoints")

    # Webhook trigger client
    p_trig = sub.add_parser("trigger", help="Send a webhook trigger to the running daemon")
    p_trig.add_argument("--host", default="127.0.0.1")
    p_trig.add_argument("--port", type=int, default=4321)
    p_trig.add_argument("--trigger", default="cli_trigger")
    p_trig.add_argument("--no-wait", action="store_true")
    p_trig.add_argument("--token", help="Optional Bearer token")
    p_trig.add_argument("--changed", nargs="*")

    # Audit log viewer
    sub.add_parser("runs", help="Show shared-memory run history (runs.jsonl)")

    args = parser.parse_args(argv)
    env_root = os.environ.get("DOCSYNC_REPO_ROOT")
    cfg = load_config(args.config, root=Path(env_root) if env_root else None)

    if args.cmd == "facts":
        facts = extract_facts(cfg)
        out = write_facts(cfg, facts)
        s = facts["summary"]
        print(f"wrote {out.relative_to(cfg.root)}: {s['pages']} pages, {s['cli_options']} flags, {s['slash_commands']} cmds, {s['settings_keys']} keys, {s['env_vars']} env vars")
        return 0

    if args.cmd == "seed":
        facts = extract_facts(cfg)
        write_facts(cfg, facts)
        ledger = seed_ledger_from_facts(cfg, facts)
        out = save_ledger(cfg, ledger)
        print(f"seeded {out.relative_to(cfg.root)} at HEAD {facts['git_head']} ({len(ledger['pages'])} pages)")
        return 0

    if args.cmd == "plan":
        facts = extract_facts(cfg)
        write_facts(cfg, facts)
        plan = build_plan(cfg, facts, base=args.base, explicit_changed=args.changed)
        c = plan["counts"]
        print(f"plan: {c['fresh']} fresh, {c['impacted_assisted']} impacted, {c['stale_editorial']} editorial drift, {c['generated_drift']} generated drift, {c['packets']} packet(s)")
        return 0

    if args.cmd == "sync":
        facts = extract_facts(cfg)
        write_facts(cfg, facts)
        plan = build_plan(cfg, facts, base=args.base, explicit_changed=args.changed)
        cmd_list = shlex.split(args.runner_cmd) if args.runner_cmd else None
        results = run_sync(cfg, facts, plan, runner=args.runner, command=cmd_list, apply=args.apply)
        for r in results:
            print(f"  {r.slug}: {r.status}" + (f" ({r.reason})" if r.reason else ""))
        print(f"sync complete: {len(results)} packet(s) processed (apply={args.apply})")
        return 0

    if args.cmd == "verify":
        facts = _load_or_extract_facts(cfg, force=True)
        report = verify_all(cfg, facts)
        c = report["counts"]
        print(f"verify: {c['pass']} pass, {c['warn']} warn, {c['fail']} fail")
        for check in report["checks"]:
            if check["status"] != "pass":
                print(f"  [{check['status'].upper()}] {check['title']}: {check['detail']}")
        return 0 if report["ok"] else 1

    if args.cmd == "viewer":
        facts = _load_or_extract_facts(cfg, force=True)
        plan = build_plan(cfg, facts)
        verify = verify_all(cfg, facts)
        out = build_viewer(cfg, facts, plan, verify, out_path=args.out)
        print(f"wrote viewer: {out}")
        return 0

    if args.cmd == "build":
        facts = extract_facts(cfg)
        write_facts(cfg, facts)
        plan = build_plan(cfg, facts, base=args.base, explicit_changed=args.changed)
        verify = verify_all(cfg, facts)
        out = build_viewer(cfg, facts, plan, verify)
        s = facts["summary"]
        vc = verify["counts"]
        pc = plan["counts"]
        print(f"facts:  {s['pages']} pages, {s['cli_options']} flags, {s['slash_commands']} cmds, {s['settings_keys']} keys, {s['env_vars']} env vars")
        print(f"plan:   {pc['fresh']} fresh, {pc['impacted_assisted']} impacted, {pc['stale_editorial']} editorial drift, {pc['packets']} packet(s)")
        print(f"verify: {vc['pass']} pass, {vc['warn']} warn, {vc['fail']} fail")
        print(f"viewer: {out.relative_to(cfg.root)}")
        if cfg.viewer_mirror:
            print(f"mirror: {cfg.viewer_mirror.relative_to(cfg.root)}")
        return 0 if verify["ok"] else 1

    if args.cmd == "worker-run":
        cmd_list = shlex.split(args.runner_cmd) if args.runner_cmd else None
        record = run_worker_cycle(
            cfg,
            trigger=args.trigger,
            isolation=args.isolation,
            runner=args.runner,
            runner_cmd=cmd_list,
            auto_regen=not args.no_auto_regen,
            auto_blocks=not args.no_auto_blocks,
            base=args.base,
            explicit_changed=args.changed,
            rebuild_viewer=not args.no_viewer,
        )
        print(
            f"worker {record['run_id']} (pid={record['pid']}): "
            f"regen={len(record['regenerated'])} updated={len(record['updated'])} "
            f"up_to_date={len(record['up_to_date'])} verify_ok={record['verify_ok']}"
        )
        print("DOCSYNC_RESULT:" + json.dumps(record, ensure_ascii=False))
        return 0 if record["verify_ok"] else 1

    if args.cmd == "ci":
        try:
            body = run_ci(cfg, args.base, provider=args.provider, model=args.model)
        except CiError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 1
        args.body.write_text(body, encoding="utf-8")
        print(body)
        return 0

    if args.cmd == "gaps":
        if args.draft:
            result = run_gap_cycle(cfg, trigger=args.trigger, topic=args.topic)
            print(f"{result['uncovered']} uncovered files, {result['sorted']} sorted, {len(result['staged'])} drafts staged, {len(result['waiting'])} topics waiting")
            for line in [*result["staged"], *result["errors"]]:
                print(f"  {line}")
            print("DOCSYNC_RESULT:" + json.dumps(result))
            return 0
        known = load_gaps(cfg)["files"]
        for path, info in find_uncovered(cfg).items():
            entry = known.get(path, {})
            print(f"{entry.get('target') or entry.get('verdict', 'new')}\t{path}{' (not in git)' if info['new'] else ''}")
        return 0

    if args.cmd == "serve":
        daemon = DispatcherDaemon(
            cfg,
            host=args.host,
            port=args.port,
            interval=args.interval,
            audit_interval=args.audit_interval,
            isolation=args.isolation,
            runner=args.runner,
            runner_cmd=args.runner_cmd,
            auto_regen=not args.no_auto_regen,
            auto_blocks=not args.no_auto_blocks,
            token=args.token,
            run_initial=not args.no_initial_run,
        )
        return daemon.serve_forever()

    if args.cmd == "daemon":
        if args.action == "status":
            print(json.dumps(get_daemon_status(cfg), indent=2))
            return 0
        if args.action == "logs":
            lp = _log_path(cfg)
            if lp.exists():
                lines = lp.read_text(encoding="utf-8").splitlines()[-60:]
                print("\n".join(lines))
            else:
                print("(no daemon log yet)")
            return 0
        if args.action == "stop":
            print(json.dumps(stop_background_daemon(cfg), indent=2))
            return 0
        if args.action == "start":
            st = start_background_daemon(
                cfg,
                host=args.host,
                port=args.port,
                interval=args.interval,
                audit_interval=args.audit_interval,
                isolation=args.isolation,
                runner=args.runner,
                runner_cmd=args.runner_cmd,
                auto_regen=not args.no_auto_regen,
                auto_blocks=not args.no_auto_blocks,
                token=args.token,
            )
            print(json.dumps(st, indent=2))
            return 0

    if args.cmd == "trigger":
        res = trigger_daemon(
            host=args.host,
            port=args.port,
            trigger=args.trigger,
            wait=not args.no_wait,
            token=args.token,
            changed=args.changed,
        )
        print(json.dumps(res, indent=2))
        return 0

    if args.cmd == "runs":
        print(json.dumps({"memory": load_memory(cfg), "runs": load_runs(cfg, limit=25)}, indent=2))
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
