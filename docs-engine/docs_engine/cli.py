"""Command line for docs-engine (docsync)."""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shlex
import sys

from .autopilot import run_autopilot, run_autopilot_revise
from .config import load_config
from .context import AutopilotError
from .extract import extract_facts, write_facts
from .service import Service, _log_path, service_status, start_service, stop_service
from .verify import verify_all
from .viewer import build_viewer


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="docsync", description="Keeps the docs in step with the code.")
    parser.add_argument("--config", type=Path, default=Path(__file__).resolve().parents[1] / "docs.json", help="Path to docs.json")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("facts", help="Write the commands, flags, settings and variables found in the source")
    sub.add_parser("verify", help="Check links, navigation, coverage and generated pages")
    sub.add_parser("build", help="Build the local page once")

    p_auto = sub.add_parser("autopilot", help="Research changes with a sandboxed srn agent and draft docs edits")
    auto_sub = p_auto.add_subparsers(dest="autopilot_cmd", required=True)

    p_auto_run = auto_sub.add_parser("run", help="Research BASE...HEAD in a sandbox and emit docs patch + PR metadata")
    p_auto_run.add_argument("--base", required=True, help="Last commit already processed")
    p_auto_run.add_argument("--head", default="HEAD", help="Target commit/ref (default: HEAD)")
    p_auto_run.add_argument("--pr-context", type=Path, help="Optional JSON file with merged PR discussions")
    p_auto_run.add_argument("--out-dir", type=Path, required=True, help="Directory for docs.patch, body.md, meta.json")
    p_auto_run.add_argument("--runner", choices=("srn", "command"), default="srn")
    p_auto_run.add_argument("--runner-cmd", help="Command string when --runner=command")
    p_auto_run.add_argument("--provider", default="", help="srn provider (default: docs.json)")
    p_auto_run.add_argument("--model", default="", help="srn model")
    p_auto_run.add_argument("--thinking", default="", help="srn thinking level")
    p_auto_run.add_argument("--no-sandbox", action="store_true", help="Disable srn --sandbox (local debugging only)")
    p_auto_run.add_argument("--daily", action="store_true", help="With no new commits, fact-check a few pages instead")
    p_auto_run.add_argument("--pages", nargs="+", metavar="PAGE", help="With --daily, check and lighten these pages")
    p_auto_run.add_argument("--trigger", default="autopilot")

    p_auto_rev = auto_sub.add_parser("revise", help="Revise an open docs PR from review comments (capped rounds)")
    p_auto_rev.add_argument("--comments", type=Path, required=True, help="JSON file with PR review comments")
    p_auto_rev.add_argument("--base-branch", default="main")
    p_auto_rev.add_argument("--pr", type=int, default=0, help="Pull request number")
    p_auto_rev.add_argument("--round", type=int, default=None, help="Override revision round number")
    p_auto_rev.add_argument("--max-revisions", type=int, default=None, help="Override max revision rounds")
    p_auto_rev.add_argument("--out-dir", type=Path, required=True, help="Directory for docs.patch, reply.md, meta.json")
    p_auto_rev.add_argument("--runner", choices=("srn", "command"), default="srn")
    p_auto_rev.add_argument("--runner-cmd", help="Command string when --runner=command")
    p_auto_rev.add_argument("--provider", default="", help="srn provider (default: docs.json)")
    p_auto_rev.add_argument("--model", default="", help="srn model")
    p_auto_rev.add_argument("--thinking", default="", help="srn thinking level")
    p_auto_rev.add_argument("--no-sandbox", action="store_true", help="Disable srn --sandbox (local debugging only)")
    p_auto_rev.add_argument("--trigger", default="autopilot_revise")

    p_serve = sub.add_parser("serve", help="Serve the local page in this terminal")
    p_daemon = sub.add_parser("daemon", help="Serve the local page in the background")
    p_daemon.add_argument("action", choices=("start", "stop", "status", "logs"))
    for p in (p_serve, p_daemon):
        p.add_argument("--host", default="127.0.0.1")
        p.add_argument("--port", type=int, default=4321)
        p.add_argument("--token", default="", help="Require this token for actions")

    args = parser.parse_args(argv)
    env_root = os.environ.get("DOCSYNC_REPO_ROOT")
    cfg = load_config(args.config, root=Path(env_root) if env_root else None)

    if args.cmd == "facts":
        print(f"wrote {write_facts(cfg, extract_facts(cfg)).relative_to(cfg.root)}")
        return 0

    if args.cmd in {"verify", "build"}:
        facts = extract_facts(cfg)
        report = verify_all(cfg, facts)
        if args.cmd == "build":
            print(f"wrote {build_viewer(cfg, facts, report)}")
        c = report["counts"]
        print(f"verify: {c['pass']} pass, {c['warn']} warn, {c['fail']} fail")
        for check in report["checks"]:
            if check["status"] != "pass":
                print(f"  [{check['status'].upper()}] {check['title']}: {check['detail']}")
        return 0 if report["ok"] else 1

    if args.cmd == "autopilot":
        cmd_list = shlex.split(args.runner_cmd) if args.runner_cmd else None
        try:
            if args.autopilot_cmd == "run":
                meta = run_autopilot(
                    cfg,
                    args.base,
                    head=args.head,
                    pr_context_path=args.pr_context,
                    runner=args.runner,
                    runner_cmd=cmd_list,
                    sandbox=not args.no_sandbox,
                    provider=args.provider,
                    model=args.model,
                    thinking=args.thinking,
                    out_dir=args.out_dir,
                    trigger=args.trigger,
                    is_daily=args.daily,
                    only_pages=args.pages,
                )
            else:
                meta = run_autopilot_revise(
                    cfg,
                    args.comments,
                    base_branch=args.base_branch,
                    pr_number=args.pr,
                    revision_round=args.round,
                    max_revisions=args.max_revisions,
                    runner=args.runner,
                    runner_cmd=cmd_list,
                    sandbox=not args.no_sandbox,
                    provider=args.provider,
                    model=args.model,
                    thinking=args.thinking,
                    out_dir=args.out_dir,
                    trigger=args.trigger,
                )
        except AutopilotError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 1
        print(json.dumps(meta, indent=2, ensure_ascii=False))
        return 0

    if args.cmd == "serve":
        return Service(cfg, host=args.host, port=args.port, token=args.token).serve()

    if args.action == "logs":
        log = _log_path(cfg)
        print("\n".join(log.read_text(encoding="utf-8").splitlines()[-60:]) if log.exists() else "(no log yet)")
        return 0
    act = {"status": service_status, "stop": stop_service}.get(args.action)
    print(json.dumps(act(cfg) if act else start_service(cfg, args.host, args.port, args.token), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
