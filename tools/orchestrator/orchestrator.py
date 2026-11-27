#!/usr/bin/env python3
"""Observable orchestration CLI for Codex supervising Antigravity CLI (agy)."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional

if __package__ is None or __package__ == "":
    _pkg_parent = str(Path(__file__).resolve().parent.parent)
    if _pkg_parent not in sys.path:
        sys.path.insert(0, _pkg_parent)
    __package__ = "orchestrator"

from .agy_runner import VALID_EFFORTS, VALID_MODES, run_agy_task
from .redaction import redact_text
from .routing import route_worker
from .server import serve_forever
from .state import (
    VALID_SOURCES,
    VALID_STATUSES,
    VALID_WORKER_PROFILES,
    OrchestratorError,
    StateStore,
    ValidationError,
    find_repo_root,
)
from .worker_health import check_worker_health


def _build_parser() -> argparse.ArgumentParser:
    epilog = """
Workflow & Boundaries:
  - Codex acts as supervisor (plans, emits milestone/gate events, coordinates reviewers).
  - agy (Antigravity CLI) is the sole writer for business/engineering files.
  - At most one writer task (non-empty write_scope) may be running per run;
    read-only reviewers (empty write_scope) may run in parallel.
  - Runtime state is stored under <repo>/.orchestrator/ (state.json, events.jsonl, logs/).

Environment Overrides:
  MOVIEPILOT_AGY               Path to legacy agy binary (default: /opt/homebrew/bin/agy)
  MOVIEPILOT_AGY_WORKBUDDY     Path to agy-ds binary for workbuddy_flash (default: ~/.local/bin/agy-ds)
  MOVIEPILOT_AGY_GEMINI        Path to agy-gemini binary for gemini4_high/gemini4_xhigh (default: ~/.local/bin/agy-gemini)
  MOVIEPILOT_GEMINI_HIGH_MODEL Model passed for gemini4_high (default: gemini-4-hydrogen-high)
  MOVIEPILOT_GEMINI_XHIGH_MODEL Model passed for gemini4_xhigh (default: gemini-4-hydrogen-xhigh)
  MOVIEPILOT_WORKBUDDY_HEALTH_URL WorkBuddy bridge health URL (default: http://192.168.50.81:8799/health)
  MOVIEPILOT_WORKBUDDY_HEALTH_TIMEOUT WorkBuddy health timeout in seconds, clamped to 0.5..30 (default: 3)
  MOVIEPILOT_ORCHESTRATOR_DIR  Override .orchestrator runtime directory

Worker Profiles (run-agy --worker-profile):
  legacy           MOVIEPILOT_AGY, no forced --model, default effort: medium
  workbuddy_flash  MOVIEPILOT_AGY_WORKBUDDY, no --model (session-pinned; records wb-deepseek-v4.1-flash), default effort: none (no effort override)
  gemini4_high     MOVIEPILOT_AGY_GEMINI, --model MOVIEPILOT_GEMINI_HIGH_MODEL, default effort: high
  gemini4_xhigh    MOVIEPILOT_AGY_GEMINI, --model MOVIEPILOT_GEMINI_XHIGH_MODEL, default effort: xhigh
  Resolution order: explicit CLI --worker-profile -> task.worker_profile -> legacy.
  Rejects conflicts with non-legacy task profiles and cross-profile --conversation resumes.
  workbuddy_flash runs a health preflight before launch (fails closed unless --fallback-on-health-failure is set).
  --allow-all-tools remains opt-in across all profiles.

Quick Examples:
  python3 tools/orchestrator/orchestrator.py init --title "Feature Sync" --plan tools/orchestrator/examples/plan.json
  python3 tools/orchestrator/orchestrator.py init --title "Auto-Routed Run" --plan tools/orchestrator/examples/plan.json --auto-route
  python3 tools/orchestrator/orchestrator.py route --signals-json '{"expected_files": 1, "expected_net_lines": 40, "deterministic_gate": true, "change_kind": "ui", "cross_module": false, "write_scope_count": 1}'
  python3 tools/orchestrator/orchestrator.py health --worker-profile workbuddy_flash
  python3 tools/orchestrator/orchestrator.py serve --host 127.0.0.1 --port 8765
  python3 tools/orchestrator/orchestrator.py event --run-id RUN --task-id t1 --source codex --status running --message "Starting review"
  python3 tools/orchestrator/orchestrator.py run-agy --run-id RUN --task-id t2 --prompt-file prompt.txt --schema tools/orchestrator/examples/agy-result.schema.json --mode auto --effort medium
  python3 tools/orchestrator/orchestrator.py run-agy --run-id RUN --task-id t2 --prompt-file prompt.txt --worker-profile gemini4_high
  python3 tools/orchestrator/orchestrator.py run-agy --run-id RUN --task-id t2 --prompt-file rework.txt --conversation CONV_ID
  python3 tools/orchestrator/orchestrator.py event --task-id __run__ --status passed|failed|blocked --kind result --run-id RUN --source codex --message "Final run outcome"
  python3 tools/orchestrator/orchestrator.py checkpoint --run-id RUN [--output PATH]
  python3 tools/orchestrator/orchestrator.py status --run-id RUN --json
"""
    parser = argparse.ArgumentParser(
        prog="orchestrator.py",
        description="Self-contained observable orchestration CLI for Codex supervising agy.",
        epilog=epilog,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "--runtime-dir",
        type=Path,
        default=None,
        help="Optional override for runtime directory (default: <repo>/.orchestrator).",
    )

    subparsers = parser.add_subparsers(dest="command", required=True, metavar="COMMAND")

    # init
    p_init = subparsers.add_parser(
        "init",
        help="Initialize a new orchestration run (optionally from a DAG plan JSON).",
        description=(
            "Create a new run in .orchestrator/state.json and append an initial event. "
            "If --plan is provided, validates task IDs, dependencies, and DAG acyclicity. "
            "Each plan task must include: id, title, depends_on, agent, write_scope, gates, status."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p_init.add_argument("--title", required=True, help="Human-readable title for the run.")
    p_init.add_argument("--plan", type=Path, default=None, help="Path to plan JSON file.")
    p_init.add_argument("--run-id", default=None, help="Optional explicit run ID (auto-generated if omitted).")
    p_init.add_argument(
        "--auto-route",
        action="store_true",
        help=(
            "Opt-in deterministic worker_profile routing for plan tasks missing worker_profile "
            "(uses each task's optional routing_signals and defaults uncertainty to gemini4_high)."
        ),
    )

    # route
    p_route = subparsers.add_parser(
        "route",
        help="Compute deterministic worker_profile routing decision from signals.",
        description=(
            "Evaluate routing signals against the deterministic worker-routing policy "
            "and output a compact JSON decision (worker_profile, fallback_profile, route_reason)."
        ),
    )
    route_input_group = p_route.add_mutually_exclusive_group(required=True)
    route_input_group.add_argument(
        "--signals-json",
        default=None,
        help="Inline JSON object string containing routing signals.",
    )
    route_input_group.add_argument(
        "--signals-file",
        type=Path,
        default=None,
        help="Path to a JSON file containing a routing signals object.",
    )

    # health
    p_health = subparsers.add_parser(
        "health",
        help="Check WorkBuddy worker bridge health (read-only, no run or task required).",
        description=(
            "Perform a bounded read-only HTTP GET health check for workbuddy_flash "
            "using MOVIEPILOT_WORKBUDDY_HEALTH_URL and MOVIEPILOT_WORKBUDDY_HEALTH_TIMEOUT. "
            "Prints compact JSON and exits nonzero on failure."
        ),
    )
    p_health.add_argument(
        "--worker-profile",
        default="workbuddy_flash",
        choices=VALID_WORKER_PROFILES,
        help="Worker profile to check (default: workbuddy_flash).",
    )

    # serve
    p_serve = subparsers.add_parser(
        "serve",
        help="Start the local HTTP dashboard and SSE event stream.",
        description=(
            "Serve the self-contained dark developer dashboard on loopback HTTP + SSE. "
            "Exposes /, /api/health, /api/state, and /api/events. "
            "Refuses non-loopback hosts unless --allow-remote is passed."
        ),
    )
    p_serve.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1).")
    p_serve.add_argument("--port", type=int, default=8765, help="Bind port (default: 8765).")
    p_serve.add_argument("--run-id", default=None, help="Optional default run ID to focus in UI.")
    p_serve.add_argument(
        "--allow-remote",
        action="store_true",
        help="Explicitly allow binding to a non-loopback host (unsafe on untrusted networks).",
    )

    # event
    p_event = subparsers.add_parser(
        "event",
        help="Append a normalized event and update task/run status.",
        description=(
            "Record a redacted operational event in events.jsonl and atomically update state.json. "
            "Enforces dependency readiness and single-writer concurrency when transitioning a writer task to 'running'. "
            "For final run-level reporting, use: "
            "event --task-id __run__ --status passed|failed|blocked --kind result ..."
        ),
    )
    p_event.add_argument("--run-id", required=True, help="Target run ID.")
    p_event.add_argument(
        "--task-id",
        required=True,
        help="Target task ID (or '__run__' for a run-level milestone).",
    )
    p_event.add_argument(
        "--source",
        required=True,
        choices=VALID_SOURCES,
        help=f"Event emitter source ({', '.join(VALID_SOURCES)}).",
    )
    p_event.add_argument(
        "--status",
        required=True,
        choices=VALID_STATUSES,
        help=f"Task/event status ({', '.join(VALID_STATUSES)}).",
    )
    p_event.add_argument("--message", required=True, help="Concise operational status message.")
    p_event.add_argument(
        "--details",
        default=None,
        help="Optional JSON object string with safe metadata (automatically redacted).",
    )
    p_event.add_argument("--step", default=None, help="Optional readable step label.")
    p_event.add_argument(
        "--kind",
        default="status",
        choices=("status", "step", "milestone", "result", "error", "warning"),
        help="Optional event classification (default: status).",
    )

    # run-agy
    p_agy = subparsers.add_parser(
        "run-agy",
        help="Run agy in stream-json mode for a task and stream live normalized events.",
        description=(
            "Invoke agy -p <prompt> --mode <mode> --output-format stream-json (optionally with "
            "--conversation <id> for rework), persist redacted NDJSON and stderr logs under "
            ".orchestrator/logs/<run_id>/, and stream redacted GitHub-Actions-style progress events "
            "to events.jsonl and state.json in real time."
        ),
        epilog=(
            "Worker Profiles & Environment Overrides:\n"
            "  legacy           MOVIEPILOT_AGY (default /opt/homebrew/bin/agy), no --model, effort=medium\n"
            "  workbuddy_flash  MOVIEPILOT_AGY_WORKBUDDY (default ~/.local/bin/agy-ds), no --model, no effort override by default\n"
            "  gemini4_high     MOVIEPILOT_AGY_GEMINI (default ~/.local/bin/agy-gemini), --model MOVIEPILOT_GEMINI_HIGH_MODEL, effort=high\n"
            "  gemini4_xhigh    MOVIEPILOT_AGY_GEMINI (default ~/.local/bin/agy-gemini), --model MOVIEPILOT_GEMINI_XHIGH_MODEL, effort=xhigh\n"
            "Resolution precedence: explicit --worker-profile -> task.worker_profile -> legacy."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p_agy.add_argument("--run-id", required=True, help="Target run ID.")
    p_agy.add_argument("--task-id", required=True, help="Target task ID.")
    p_agy.add_argument("--prompt-file", required=True, type=Path, help="Path to prompt text file.")
    p_agy.add_argument(
        "--worker-profile",
        default=None,
        choices=VALID_WORKER_PROFILES,
        help=(
            "Optional worker profile override (default: None; resolves CLI -> task.worker_profile -> legacy; "
            f"choices: {', '.join(VALID_WORKER_PROFILES)})."
        ),
    )
    p_agy.add_argument(
        "--conversation",
        default=None,
        help="Optional agy conversation ID to resume for rework (--conversation CONVERSATION_ID).",
    )
    p_agy.add_argument("--schema", default=None, type=Path, help="Optional JSON schema path (--json-schema).")
    p_agy.add_argument(
        "--mode",
        default="auto",
        choices=VALID_MODES,
        help=f"agy execution mode (default: auto; choices: {', '.join(VALID_MODES)}).",
    )
    p_agy.add_argument(
        "--effort",
        default=None,
        choices=VALID_EFFORTS,
        help=(
            "agy reasoning effort override (default: None; uses profile default: "
            "medium for legacy, no effort override for workbuddy_flash, high for gemini4_high, xhigh for gemini4_xhigh; "
            f"choices: {', '.join(VALID_EFFORTS)})."
        ),
    )
    p_agy.add_argument(
        "--allow-all-tools",
        action="store_true",
        help="Pass --dangerously-skip-permissions to agy (off by default).",
    )
    p_agy.add_argument(
        "--print-timeout",
        default="0",
        help="Timeout passed to agy --print-timeout (default: 0; e.g. 0, 30, 5m).",
    )
    p_agy.add_argument(
        "--fallback-on-health-failure",
        action="store_true",
        help=(
            "Allow a single one-way pre-launch fallback from workbuddy_flash to the task's "
            "configured fallback_profile (gemini4_high or gemini4_xhigh only) when WorkBuddy health preflight fails; "
            "disallowed when --conversation is provided."
        ),
    )

    # status
    p_status = subparsers.add_parser(
        "status",
        help="Display concise human status or full JSON state for a run.",
        description="Read .orchestrator/state.json and print run/task summary in text or --json format.",
    )
    p_status.add_argument("--run-id", default=None, help="Run ID to inspect (default: active/latest run).")
    p_status.add_argument("--json", action="store_true", dest="as_json", help="Output machine-readable JSON.")

    # checkpoint
    p_checkpoint = subparsers.add_parser(
        "checkpoint",
        help="Write a concise context-recovery checkpoint for a run.",
        description=(
            "Write a redacted context-recovery checkpoint JSON (and Markdown sibling) under "
            ".orchestrator/checkpoints/<run_id>.json (or --output PATH) without secrets or full logs."
        ),
    )
    p_checkpoint.add_argument("--run-id", required=True, help="Target run ID.")
    p_checkpoint.add_argument(
        "--output",
        type=Path,
        default=None,
        help="Optional output file path (default: .orchestrator/checkpoints/<run_id>.json).",
    )

    return parser


def _format_human_status(run_obj: Optional[Dict[str, Any]], all_runs: Dict[str, Any]) -> str:
    if run_obj is None:
        return "No runs recorded in .orchestrator/state.json."
    lines: List[str] = [
        f"Run: {run_obj.get('run_id')}  [{run_obj.get('status')}]  {run_obj.get('title')}",
        f"Updated: {run_obj.get('updated_at')}  (total runs in store: {len(all_runs)})",
    ]
    tasks = sorted(run_obj.get("tasks", []), key=lambda t: t.get("order", 0))
    if not tasks:
        lines.append("Tasks: (none)")
        return "\n".join(lines)
    lines.append("Tasks:")
    for t in tasks:
        deps = ",".join(t.get("depends_on") or []) or "-"
        role = "writer" if t.get("is_writer") else "read-only"
        step = t.get("current_step") or "-"
        conv = f", conv:{t.get('conversation_id')}" if t.get("conversation_id") else ""
        prof_bits: List[str] = []
        profile = t.get("worker_profile")
        backend = t.get("backend")
        model = t.get("model")
        if profile and (t.get("agent") == "agy" or profile != "legacy" or backend or model):
            prof_bits.append(f"profile:{redact_text(str(profile), max_len=40)}")
        if backend:
            prof_bits.append(f"backend:{redact_text(str(backend), max_len=40)}")
        if model:
            prof_bits.append(f"model:{redact_text(str(model), max_len=80)}")
        prof_str = (", " + ", ".join(prof_bits)) if prof_bits else ""
        lines.append(
            f"  - {t.get('id')} [{t.get('status')}] ({t.get('agent')}/{role}, deps:{deps}{prof_str}{conv}) "
            f"{t.get('title')} | step: {step}"
        )
    return "\n".join(lines)


def main(argv: Optional[List[str]] = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)

    try:
        if args.command == "health":
            result = check_worker_health(worker_profile=args.worker_profile)
            sys.stdout.write(result.to_json() + "\n")
            return 0 if result.ok else 1

        if args.command == "route":
            if args.signals_json is not None:
                try:
                    raw_signals = json.loads(args.signals_json)
                except json.JSONDecodeError as exc:
                    raise ValidationError(f"Invalid --signals-json: {exc}") from exc
            else:
                signals_file = Path(args.signals_file)
                if not signals_file.exists() or not signals_file.is_file():
                    raise ValidationError(f"Signals file not found: {signals_file}")
                try:
                    raw_signals = json.loads(signals_file.read_text(encoding="utf-8"))
                except json.JSONDecodeError as exc:
                    raise ValidationError(
                        f"Invalid JSON in signals file {signals_file}: {exc}"
                    ) from exc

            if not isinstance(raw_signals, dict):
                raise ValidationError("Routing signals must be a JSON object.")

            decision = route_worker(raw_signals)
            sys.stdout.write(json.dumps(decision.to_dict(), indent=2, ensure_ascii=False) + "\n")
            return 0

        store = StateStore(runtime_dir=args.runtime_dir)

        if args.command == "init":
            run_obj = store.init_run(
                title=args.title,
                plan_path=args.plan,
                run_id=args.run_id,
                auto_route=args.auto_route,
            )
            sys.stdout.write(
                f"Initialized run {run_obj['run_id']} ({run_obj['status']}) "
                f"with {len(run_obj.get('tasks', []))} task(s).\n"
            )
            return 0

        if args.command == "serve":
            serve_forever(
                store=store,
                host=args.host,
                port=args.port,
                default_run_id=args.run_id,
                allow_remote=args.allow_remote,
            )
            return 0

        if args.command == "event":
            parsed_details: Optional[Dict[str, Any]] = None
            if args.details is not None:
                try:
                    raw_obj = json.loads(args.details)
                except json.JSONDecodeError as exc:
                    raise ValidationError(f"Invalid --details JSON: {exc}") from exc
                if not isinstance(raw_obj, dict):
                    raise ValidationError("--details must be a JSON object.")
                parsed_details = raw_obj

            run_obj, evt = store.record_event(
                run_id=args.run_id,
                task_id=args.task_id,
                source=args.source,
                status=args.status,
                message=args.message,
                details=parsed_details,
                step=args.step,
                kind=args.kind,
            )
            sys.stdout.write(
                f"[{evt['seq']}] {run_obj['run_id']}/{evt['task_id']} -> {evt['status']}: {evt['message']}\n"
            )
            return 0

        if args.command == "run-agy":
            exit_code, run_obj = run_agy_task(
                store=store,
                run_id=args.run_id,
                task_id=args.task_id,
                prompt_file=args.prompt_file,
                schema_path=args.schema,
                mode=args.mode,
                effort=args.effort,
                allow_all_tools=args.allow_all_tools,
                print_timeout=args.print_timeout,
                cwd=find_repo_root(),
                conversation_id=args.conversation,
                worker_profile=args.worker_profile,
                fallback_on_health_failure=args.fallback_on_health_failure,
            )
            sys.stdout.write(
                f"agy finished for {args.run_id}/{args.task_id} with code {exit_code} "
                f"(run status: {run_obj.get('status')}).\n"
            )
            return exit_code

        if args.command == "status":
            state = store.load_state()
            runs = state.get("runs", {})
            if args.run_id:
                run_obj = runs.get(args.run_id)
                if run_obj is None:
                    raise ValidationError(f"Unknown run_id '{args.run_id}'.")
            else:
                run_obj = store.get_run()

            if args.as_json:
                payload = {
                    "active_run_id": state.get("active_run_id"),
                    "last_seq": state.get("last_seq", 0),
                    "run": run_obj,
                    "run_ids": list(runs.keys()),
                }
                sys.stdout.write(json.dumps(payload, indent=2, ensure_ascii=False) + "\n")
            else:
                sys.stdout.write(_format_human_status(run_obj, runs) + "\n")
            return 0

        if args.command == "checkpoint":
            json_path, md_path, checkpoint = store.write_checkpoint(
                run_id=args.run_id,
                output_path=args.output,
            )
            sys.stdout.write(
                f"Wrote checkpoint for {checkpoint['run_id']} [{checkpoint['status']}]: "
                f"{json_path} (markdown: {md_path})\n"
            )
            return 0

    except OrchestratorError as exc:
        sys.stderr.write(f"Error: {redact_text(str(exc))}\n")
        return 2

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
