"""Atomic runtime state and append-only event log management."""

from __future__ import annotations

import fcntl
import json
import os
import threading
import uuid
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, Iterator, List, Optional, Tuple

from .redaction import REDACTED, redact_text, redact_value
from .routing import route_worker

VALID_SOURCES = ("codex", "codex-subagent", "agy", "reviewer", "system")
VALID_STATUSES = ("queued", "running", "passed", "failed", "blocked", "skipped")
TERMINAL_STATUSES = frozenset({"passed", "failed", "blocked", "skipped"})
_AD_HOC_ALLOWED_SOURCES = frozenset({"codex", "codex-subagent", "reviewer", "system"})
MAX_EVENT_DETAILS_BYTES = 8192

DEFAULT_WORKER_PROFILE = "legacy"
VALID_WORKER_PROFILES = ("legacy", "workbuddy_flash", "gemini4_high", "gemini4_xhigh")
WORKBUDDY_WORKER_PROFILE = "workbuddy_flash"
ALLOWED_HEALTH_FALLBACK_PROFILES = ("gemini4_high", "gemini4_xhigh")
MAX_RISK_FLAG_LEN = 64
MAX_RISK_FLAGS_COUNT = 32
MAX_ROUTE_REASON_LEN = 240
MAX_ROUTING_SIGNALS_BYTES = 4096


class OrchestratorError(Exception):
    """Base error for orchestrator state and validation failures."""


class ValidationError(OrchestratorError):
    """Raised when input arguments, plans, or transitions are invalid."""


class ConcurrencyError(OrchestratorError):
    """Raised when a single-writer concurrency rule is violated."""


def utc_now_iso() -> str:
    """Return an ISO-8601 UTC timestamp with millisecond precision."""
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def find_repo_root(start: Optional[Path] = None) -> Path:
    """Walk upward from start (or this file) to find the git repository root."""
    anchor = (start or Path(__file__).resolve()).resolve()
    if anchor.is_file():
        anchor = anchor.parent
    for candidate in (anchor, *anchor.parents):
        if (candidate / ".git").exists():
            return candidate
    return Path.cwd().resolve()


def resolve_runtime_dir(runtime_dir: Optional[Path] = None) -> Path:
    """Resolve the .orchestrator runtime directory path."""
    if runtime_dir is not None:
        return Path(runtime_dir).resolve()
    env_dir = os.environ.get("MOVIEPILOT_ORCHESTRATOR_DIR")
    if env_dir:
        return Path(env_dir).resolve()
    return find_repo_root() / ".orchestrator"


def is_writer_task(task: Dict[str, Any]) -> bool:
    """Return True if a task declares a mutable write_scope."""
    scope = task.get("write_scope")
    if scope is None:
        return False
    if isinstance(scope, str):
        cleaned = scope.strip().lower()
        return cleaned not in ("", "none", "read-only", "readonly", "[]")
    if isinstance(scope, list):
        non_empty = [
            str(item).strip().lower()
            for item in scope
            if str(item).strip().lower() not in ("", "none", "read-only", "readonly")
        ]
        return len(non_empty) > 0
    return bool(scope)


def format_checkpoint_markdown(checkpoint: Dict[str, Any]) -> str:
    """Render a concise context-recovery checkpoint as Markdown."""
    counts = checkpoint.get("counts") or {}
    lines: List[str] = [
        f"# Orchestrator Checkpoint: {checkpoint.get('run_id')}",
        "",
        f"- **Title**: {checkpoint.get('title')}",
        f"- **Status**: `{checkpoint.get('status')}`"
        + (
            f" (override: `{checkpoint.get('status_override')}`)"
            if checkpoint.get("status_override")
            else ""
        ),
        f"- **Generated At**: {checkpoint.get('generated_at')}",
        f"- **Updated At**: {checkpoint.get('updated_at')} (last_seq={checkpoint.get('last_seq', 0)})",
        (
            f"- **Counts**: total={counts.get('total', 0)}, passed={counts.get('passed', 0)}, "
            f"running={counts.get('running', 0)}, queued={counts.get('queued', 0)}, "
            f"failed={counts.get('failed', 0)}, blocked={counts.get('blocked', 0)}, "
            f"skipped={counts.get('skipped', 0)}"
        ),
        "",
        "## Current Tasks",
    ]
    current_tasks = checkpoint.get("current_tasks") or []
    if not current_tasks:
        lines.append("- None")
    else:
        for t in current_tasks:
            meta_bits: List[str] = []
            if t.get("worker_profile"):
                meta_bits.append(f"profile={t['worker_profile']}")
            if t.get("backend"):
                meta_bits.append(f"backend={t['backend']}")
            if t.get("model"):
                meta_bits.append(f"model={t['model']}")
            if t.get("current_step"):
                meta_bits.append(f"step={t['current_step']}")
            if t.get("conversation_id"):
                meta_bits.append(f"conv={t['conversation_id']}")
            meta_suffix = (" | " + " | ".join(meta_bits)) if meta_bits else ""
            lines.append(f"- `{t.get('id')}` ({t.get('agent')}): {t.get('title')}{meta_suffix}")

    lines.extend(["", "## Next Ready Tasks"])
    next_tasks = checkpoint.get("next_tasks") or []
    if not next_tasks:
        lines.append("- None")
    else:
        for t in next_tasks:
            role = "writer" if t.get("is_writer") else "read-only"
            prof = t.get("worker_profile")
            prof_suffix = (
                f", profile={prof}"
                if prof and (t.get("agent") == "agy" or prof != DEFAULT_WORKER_PROFILE)
                else ""
            )
            lines.append(f"- `{t.get('id')}` ({t.get('agent')}/{role}{prof_suffix}): {t.get('title')}")

    lines.extend(["", "## Open Blockers"])
    blockers = checkpoint.get("open_blockers") or []
    if not blockers:
        lines.append("- None")
    else:
        for b in blockers:
            if b.get("scope") == "dependency":
                deps = ", ".join(f"{d['id']}={d['status']}" for d in b.get("blocked_by") or [])
                lines.append(f"- `{b.get('task_id')}` waiting on failed/blocked deps: {deps}")
            else:
                prof_bits: List[str] = []
                if b.get("worker_profile"):
                    prof_bits.append(f"profile={b['worker_profile']}")
                if b.get("backend"):
                    prof_bits.append(f"backend={b['backend']}")
                if b.get("model"):
                    prof_bits.append(f"model={b['model']}")
                prof_str = f" ({', '.join(prof_bits)})" if prof_bits else ""
                lines.append(f"- `{b.get('task_id')}` [{b.get('status')}]{prof_str}: {b.get('message')}")

    commits = checkpoint.get("task_commits") or {}
    convs = checkpoint.get("task_conversation_ids") or {}
    profiles = checkpoint.get("task_profiles") or {}
    if commits or convs or profiles:
        lines.extend(["", "## Task Artifacts"])
        for tid in sorted(set(commits.keys()) | set(convs.keys()) | set(profiles.keys())):
            parts: List[str] = []
            if tid in profiles:
                p_info = profiles[tid] or {}
                if p_info.get("worker_profile"):
                    parts.append(f"profile={p_info['worker_profile']}")
                if p_info.get("backend"):
                    parts.append(f"backend={p_info['backend']}")
                if p_info.get("model"):
                    parts.append(f"model={p_info['model']}")
            if tid in commits:
                parts.append(f"commits={', '.join(commits[tid])}")
            if tid in convs:
                parts.append(f"conversation_id={convs[tid]}")
            lines.append(f"- `{tid}`: {'; '.join(parts)}")

    lines.extend(["", "## Recent Events"])
    recent = checkpoint.get("recent_events") or []
    if not recent:
        lines.append("- None")
    else:
        for evt in recent:
            lines.append(
                f"- [{evt.get('seq')}] `{evt.get('task_id')}` ({evt.get('source')}) "
                f"`{evt.get('status')}`: {evt.get('message')}"
            )
    lines.append("")
    return "\n".join(lines)


def compute_run_status(tasks: List[Dict[str, Any]], fallback: str = "queued") -> str:
    """Derive overall run status from its tasks."""
    if not tasks:
        return fallback
    statuses = [t.get("status", "queued") for t in tasks]
    if any(s == "running" for s in statuses):
        return "running"
    if any(s == "failed" for s in statuses):
        return "failed"
    if any(s == "blocked" for s in statuses):
        return "blocked"
    if all(s in ("passed", "skipped") for s in statuses):
        return "passed"
    if any(s in ("passed", "skipped") for s in statuses):
        return "running"
    return "queued"


def _bound_routing_signals(raw_signals: Any, task_id: str) -> Optional[Dict[str, Any]]:
    """Validate, redact, and bound optional routing_signals metadata on a plan task."""
    if raw_signals is None:
        return None
    if not isinstance(raw_signals, dict):
        raise ValidationError(
            f"Task '{task_id}' field 'routing_signals' must be an object or null."
        )
    redacted = redact_value(raw_signals, max_str_len=200)
    if not isinstance(redacted, dict):
        redacted = {"value": redacted}
    encoded = json.dumps(redacted, ensure_ascii=False).encode("utf-8")
    if len(encoded) <= MAX_ROUTING_SIGNALS_BYTES:
        return redacted
    keys_preview = [redact_text(str(k), max_len=64) for k in list(redacted.keys())[:20]]
    return {
        "truncated": True,
        "original_size": len(encoded),
        "max_size": MAX_ROUTING_SIGNALS_BYTES,
        "key_count": len(redacted),
        "keys": keys_preview,
        "summary": f"routing_signals exceeded {MAX_ROUTING_SIGNALS_BYTES} byte limit and were summarized.",
    }


def _build_effective_routing_signals(
    raw_signals: Optional[Dict[str, Any]],
    task_risk_flags: List[str],
    write_scope_count: int,
) -> Optional[Dict[str, Any]]:
    """Assemble effective routing signals for auto-routing without mutating raw input."""
    if raw_signals is None:
        if task_risk_flags:
            return {
                "risk_flags": list(task_risk_flags),
                "write_scope_count": write_scope_count,
            }
        return None
    effective: Dict[str, Any] = dict(raw_signals)
    if "write_scope_count" not in effective:
        effective["write_scope_count"] = write_scope_count
    if task_risk_flags:
        sig_flags = effective.get("risk_flags")
        if "risk_flags" not in effective or sig_flags is None:
            effective["risk_flags"] = list(task_risk_flags)
        elif (
            isinstance(sig_flags, (list, tuple))
            and len(sig_flags) <= MAX_RISK_FLAGS_COUNT
            and all(
                isinstance(flag, str) and flag.strip() and len(flag.strip()) <= MAX_RISK_FLAG_LEN
                for flag in sig_flags
            )
        ):
            merged = list(sig_flags)
            seen = {flag.strip().lower() for flag in merged}
            for flag in task_risk_flags:
                if flag.strip().lower() not in seen:
                    merged.append(flag)
                    seen.add(flag.strip().lower())
            effective["risk_flags"] = merged
    return effective


def _validate_task_profile_fields(
    task_id: str,
    item: Dict[str, Any],
    *,
    auto_route: bool = False,
    write_scope_count: int = 0,
) -> Dict[str, Any]:
    """Validate optional adaptive worker-profile routing metadata on a plan task."""
    raw_profile = item.get("worker_profile")
    has_explicit_profile = raw_profile is not None
    if not has_explicit_profile:
        worker_profile = DEFAULT_WORKER_PROFILE
    else:
        if not isinstance(raw_profile, str):
            raise ValidationError(f"Task '{task_id}' field 'worker_profile' must be a string.")
        worker_profile = raw_profile.strip()
        if worker_profile not in VALID_WORKER_PROFILES:
            raise ValidationError(
                f"Task '{task_id}' has invalid worker_profile '{raw_profile}'. "
                f"Expected one of: {', '.join(VALID_WORKER_PROFILES)}"
            )

    raw_fallback = item.get("fallback_profile")
    if raw_fallback is None:
        fallback_profile: Optional[str] = None
    else:
        if not isinstance(raw_fallback, str):
            raise ValidationError(
                f"Task '{task_id}' field 'fallback_profile' must be a string or null."
            )
        fallback_profile = raw_fallback.strip()
        if fallback_profile not in VALID_WORKER_PROFILES:
            raise ValidationError(
                f"Task '{task_id}' has invalid fallback_profile '{raw_fallback}'. "
                f"Expected null or one of: {', '.join(VALID_WORKER_PROFILES)}"
            )

    raw_flags = item.get("risk_flags")
    if raw_flags is None:
        risk_flags: List[str] = []
    else:
        if not isinstance(raw_flags, list):
            raise ValidationError(
                f"Task '{task_id}' field 'risk_flags' must be a list of short strings."
            )
        if len(raw_flags) > MAX_RISK_FLAGS_COUNT:
            raise ValidationError(
                f"Task '{task_id}' field 'risk_flags' exceeds maximum of {MAX_RISK_FLAGS_COUNT} items."
            )
        risk_flags = []
        for flag in raw_flags:
            if not isinstance(flag, str):
                raise ValidationError(
                    f"Task '{task_id}' field 'risk_flags' must contain only strings."
                )
            cleaned_flag = flag.strip()
            if not cleaned_flag:
                raise ValidationError(
                    f"Task '{task_id}' field 'risk_flags' must not contain empty strings."
                )
            if len(cleaned_flag) > MAX_RISK_FLAG_LEN:
                raise ValidationError(
                    f"Task '{task_id}' field 'risk_flags' entry exceeds {MAX_RISK_FLAG_LEN} characters."
                )
            risk_flags.append(redact_text(cleaned_flag, max_len=MAX_RISK_FLAG_LEN))

    raw_reason = item.get("route_reason")
    if raw_reason is None:
        route_reason: Optional[str] = None
    else:
        if not isinstance(raw_reason, str):
            raise ValidationError(
                f"Task '{task_id}' field 'route_reason' must be a string or null."
            )
        stripped_reason = raw_reason.strip()
        route_reason = (
            redact_text(stripped_reason, max_len=MAX_ROUTE_REASON_LEN)
            if stripped_reason
            else None
        )

    raw_signals = item.get("routing_signals")
    routing_signals = _bound_routing_signals(raw_signals, task_id)

    if auto_route and not has_explicit_profile:
        effective_signals = _build_effective_routing_signals(
            raw_signals=raw_signals,
            task_risk_flags=risk_flags,
            write_scope_count=write_scope_count,
        )
        decision = route_worker(effective_signals)
        worker_profile = decision.worker_profile
        if fallback_profile is None:
            fallback_profile = decision.fallback_profile
        if route_reason is None:
            route_reason = decision.route_reason

    if fallback_profile is not None and fallback_profile == worker_profile:
        raise ValidationError(
            f"Task '{task_id}' field 'fallback_profile' cannot reference its own "
            f"worker_profile '{worker_profile}'."
        )

    return {
        "worker_profile": worker_profile,
        "fallback_profile": fallback_profile,
        "risk_flags": risk_flags,
        "route_reason": route_reason,
        "routing_signals": routing_signals,
    }


def _validate_and_order_plan(
    plan_data: Dict[str, Any],
    *,
    auto_route: bool = False,
) -> List[Dict[str, Any]]:
    """Validate plan JSON tasks, required fields, dependencies, and DAG acyclicity."""
    if not isinstance(plan_data, dict):
        raise ValidationError("Plan JSON root must be an object.")
    raw_tasks = plan_data.get("tasks")
    if not isinstance(raw_tasks, list):
        raise ValidationError("Plan JSON must contain a 'tasks' array.")

    required_keys = ("id", "title", "depends_on", "agent", "write_scope", "gates", "status")
    seen_ids: Dict[str, Dict[str, Any]] = {}
    ordered_input: List[Dict[str, Any]] = []

    for idx, item in enumerate(raw_tasks):
        if not isinstance(item, dict):
            raise ValidationError(f"Task at index {idx} must be an object.")
        missing = [k for k in required_keys if k not in item]
        if missing:
            raise ValidationError(
                f"Task at index {idx} is missing required fields: {', '.join(missing)}"
            )
        task_id = str(item["id"]).strip()
        if not task_id:
            raise ValidationError(f"Task at index {idx} has an empty 'id'.")
        if task_id in seen_ids:
            raise ValidationError(f"Duplicate task id in plan: {task_id}")

        depends_on = item["depends_on"]
        if not isinstance(depends_on, list):
            raise ValidationError(f"Task '{task_id}' field 'depends_on' must be a list.")

        gates = item["gates"]
        if not isinstance(gates, list):
            raise ValidationError(f"Task '{task_id}' field 'gates' must be a list.")

        status = str(item["status"]).strip()
        if status not in VALID_STATUSES:
            raise ValidationError(
                f"Task '{task_id}' has invalid status '{status}'. Expected one of: {', '.join(VALID_STATUSES)}"
            )

        write_scope = item["write_scope"]
        if not isinstance(write_scope, (list, str)):
            raise ValidationError(f"Task '{task_id}' field 'write_scope' must be a list or string.")

        normalized_write_scope = (
            [redact_text(str(s)) for s in write_scope]
            if isinstance(write_scope, list)
            else ([redact_text(write_scope)] if write_scope.strip() else [])
        )
        writer_flag = is_writer_task(item)
        profile_meta = _validate_task_profile_fields(
            task_id,
            item,
            auto_route=auto_route,
            write_scope_count=(len(normalized_write_scope) if writer_flag else 0),
        )
        now = utc_now_iso()
        normalized_task: Dict[str, Any] = {
            "id": task_id,
            "title": redact_text(str(item["title"])),
            "depends_on": [str(dep).strip() for dep in depends_on if str(dep).strip()],
            "agent": str(item["agent"]).strip() or "agy",
            "write_scope": normalized_write_scope,
            "gates": [redact_text(str(g)) for g in gates],
            "status": status,
            "is_writer": writer_flag,
            "worker_profile": profile_meta["worker_profile"],
            "fallback_profile": profile_meta["fallback_profile"],
            "route_reason": profile_meta["route_reason"],
            "risk_flags": profile_meta["risk_flags"],
            "routing_signals": profile_meta["routing_signals"],
            "backend": None,
            "model": None,
            "conversation_id": None,
            "current_step": None,
            "started_at": now if status == "running" else None,
            "finished_at": now if status in TERMINAL_STATUSES else None,
            "updated_at": now,
            "duration_seconds": None,
            "usage": None,
            "last_message": None,
            "order": idx,
        }
        seen_ids[task_id] = normalized_task
        ordered_input.append(normalized_task)

    # Validate dependency references and check for cycles using Kahn's algorithm.
    in_degree: Dict[str, int] = {t["id"]: 0 for t in ordered_input}
    dependents: Dict[str, List[str]] = {t["id"]: [] for t in ordered_input}
    for task in ordered_input:
        tid = task["id"]
        for dep in task["depends_on"]:
            if dep not in seen_ids:
                raise ValidationError(f"Task '{tid}' depends on unknown task '{dep}'.")
            if dep == tid:
                raise ValidationError(f"Task '{tid}' cannot depend on itself.")
            in_degree[tid] += 1
            dependents[dep].append(tid)

    queue: List[str] = [t["id"] for t in ordered_input if in_degree[t["id"]] == 0]
    topo_order: List[str] = []
    while queue:
        current = queue.pop(0)
        topo_order.append(current)
        for nxt in dependents[current]:
            in_degree[nxt] -= 1
            if in_degree[nxt] == 0:
                queue.append(nxt)

    if len(topo_order) != len(ordered_input):
        raise ValidationError("Plan dependency graph contains a cycle.")

    result: List[Dict[str, Any]] = []
    for order_idx, tid in enumerate(topo_order):
        task_obj = seen_ids[tid]
        task_obj["order"] = order_idx
        result.append(task_obj)
    return result


class StateStore:
    """Thread-safe and multi-process-safe manager for .orchestrator runtime files."""

    def __init__(self, runtime_dir: Optional[Path] = None) -> None:
        self.runtime_dir = resolve_runtime_dir(runtime_dir)
        self.state_path = self.runtime_dir / "state.json"
        self.events_path = self.runtime_dir / "events.jsonl"
        self.lock_path = self.runtime_dir / "state.lock"
        self.logs_dir = self.runtime_dir / "logs"
        self.checkpoints_dir = self.runtime_dir / "checkpoints"

    def ensure_dirs(self) -> None:
        self.runtime_dir.mkdir(parents=True, exist_ok=True)
        self.logs_dir.mkdir(parents=True, exist_ok=True)

    def task_log_paths(self, run_id: str, task_id: str) -> Tuple[Path, Path]:
        """Return (ndjson_path, stderr_path) for a run/task and ensure directory exists."""
        safe_run = self._safe_path_segment(run_id)
        safe_task = self._safe_path_segment(task_id)
        run_log_dir = self.logs_dir / safe_run
        run_log_dir.mkdir(parents=True, exist_ok=True)
        return (
            run_log_dir / f"{safe_task}.ndjson",
            run_log_dir / f"{safe_task}.stderr.log",
        )

    @staticmethod
    def _safe_path_segment(segment: str) -> str:
        cleaned = "".join(ch if ch.isalnum() or ch in ("-", "_", ".") else "_" for ch in segment.strip())
        if not cleaned or cleaned in (".", ".."):
            raise ValidationError(f"Invalid identifier for path segment: {segment!r}")
        return cleaned

    @contextmanager
    def _locked(self, exclusive: bool = True) -> Iterator[None]:
        self.ensure_dirs()
        mode = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
        with open(self.lock_path, "a+", encoding="utf-8") as lock_file:
            fcntl.flock(lock_file.fileno(), mode)
            try:
                yield
            finally:
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)

    def _default_state(self) -> Dict[str, Any]:
        return {
            "schema_version": 1,
            "updated_at": utc_now_iso(),
            "active_run_id": None,
            "last_seq": 0,
            "runs": {},
        }

    def _read_state_unlocked(self) -> Dict[str, Any]:
        if not self.state_path.exists():
            return self._default_state()
        raw = self.state_path.read_text(encoding="utf-8")
        if not raw.strip():
            return self._default_state()
        data = json.loads(raw)
        if not isinstance(data, dict):
            return self._default_state()
        data.setdefault("schema_version", 1)
        data.setdefault("runs", {})
        data.setdefault("last_seq", 0)
        return data

    def _write_state_atomic_unlocked(self, state: Dict[str, Any]) -> None:
        self.ensure_dirs()
        state["updated_at"] = utc_now_iso()
        tmp_name = f".state.json.tmp.{os.getpid()}.{threading.get_ident()}"
        tmp_path = self.runtime_dir / tmp_name
        payload = json.dumps(state, indent=2, ensure_ascii=False) + "\n"
        with open(tmp_path, "w", encoding="utf-8") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_path, self.state_path)

    @staticmethod
    def _bound_details(details: Optional[Dict[str, Any]]) -> Dict[str, Any]:
        if details is None:
            return {}
        redacted = redact_value(details, max_str_len=2000)
        if not isinstance(redacted, dict):
            redacted = {"value": redacted}
        encoded = json.dumps(redacted, ensure_ascii=False).encode("utf-8")
        if len(encoded) <= MAX_EVENT_DETAILS_BYTES:
            return redacted
        keys_preview = [redact_text(str(k), max_len=64) for k in list(redacted.keys())[:20]]
        return {
            "truncated": True,
            "original_size": len(encoded),
            "max_size": MAX_EVENT_DETAILS_BYTES,
            "key_count": len(redacted),
            "keys": keys_preview,
            "summary": f"Event details exceeded {MAX_EVENT_DETAILS_BYTES} byte limit and were summarized.",
        }

    def _append_event_unlocked(
        self,
        state: Dict[str, Any],
        run_id: str,
        task_id: str,
        source: str,
        status: str,
        message: str,
        details: Optional[Dict[str, Any]] = None,
        step: Optional[str] = None,
        kind: str = "status",
    ) -> Dict[str, Any]:
        seq = int(state.get("last_seq", 0)) + 1
        state["last_seq"] = seq
        event = {
            "seq": seq,
            "event_id": uuid.uuid4().hex[:12],
            "timestamp": utc_now_iso(),
            "run_id": run_id,
            "task_id": task_id,
            "source": source,
            "status": status,
            "kind": kind,
            "step": redact_text(step, max_len=200) if step else None,
            "message": redact_text(message, max_len=1000),
            "details": self._bound_details(details),
        }
        line = json.dumps(event, ensure_ascii=False) + "\n"
        with open(self.events_path, "a", encoding="utf-8") as handle:
            handle.write(line)
            handle.flush()
            os.fsync(handle.fileno())
        return event

    def load_state(self) -> Dict[str, Any]:
        """Read current state under shared lock."""
        with self._locked(exclusive=False):
            return self._read_state_unlocked()

    def init_run(
        self,
        title: str,
        plan_path: Optional[Path] = None,
        run_id: Optional[str] = None,
        auto_route: bool = False,
    ) -> Dict[str, Any]:
        """Create and persist a new run, optionally seeded from a plan JSON file."""
        if not title or not title.strip():
            raise ValidationError("Run title must not be empty.")
        tasks: List[Dict[str, Any]] = []
        if plan_path is not None:
            plan_file = Path(plan_path)
            if not plan_file.exists():
                raise ValidationError(f"Plan file not found: {plan_file}")
            try:
                plan_data = json.loads(plan_file.read_text(encoding="utf-8"))
            except json.JSONDecodeError as exc:
                raise ValidationError(f"Invalid plan JSON in {plan_file}: {exc}") from exc
            tasks = _validate_and_order_plan(plan_data, auto_route=auto_route)

        resolved_run_id = (
            self._safe_path_segment(run_id)
            if run_id
            else f"run-{datetime.now(timezone.utc).strftime('%Y%m%d-%H%M%S')}-{uuid.uuid4().hex[:6]}"
        )

        with self._locked(exclusive=True):
            state = self._read_state_unlocked()
            runs = state.setdefault("runs", {})
            if resolved_run_id in runs:
                raise ValidationError(f"Run '{resolved_run_id}' already exists.")

            now = utc_now_iso()
            run_status = compute_run_status(tasks, fallback="queued")
            run_obj: Dict[str, Any] = {
                "run_id": resolved_run_id,
                "title": redact_text(title.strip(), max_len=240),
                "status": run_status,
                "created_at": now,
                "updated_at": now,
                "started_at": now if run_status == "running" else None,
                "finished_at": now if run_status in TERMINAL_STATUSES else None,
                "tasks": tasks,
            }
            runs[resolved_run_id] = run_obj
            state["active_run_id"] = resolved_run_id

            self._append_event_unlocked(
                state=state,
                run_id=resolved_run_id,
                task_id="__run__",
                source="system",
                status=run_status,
                kind="milestone",
                step="Initialize run",
                message=f"Initialized run '{run_obj['title']}' with {len(tasks)} task(s)",
                details={"task_count": len(tasks)},
            )
            self._write_state_atomic_unlocked(state)
            return run_obj

    def record_event(
        self,
        run_id: str,
        task_id: str,
        source: str,
        status: str,
        message: str,
        details: Optional[Dict[str, Any]] = None,
        step: Optional[str] = None,
        kind: str = "status",
        usage: Optional[Dict[str, Any]] = None,
        duration_seconds: Optional[float] = None,
        update_task_status: bool = True,
        conversation_id: Optional[str] = None,
        require_planned_agy: bool = False,
        disallow_already_running_writer: bool = False,
        worker_profile: Optional[str] = None,
        backend: Optional[str] = None,
        model: Optional[str] = None,
    ) -> Tuple[Dict[str, Any], Dict[str, Any]]:
        """Append a normalized event and atomically update task and run state."""
        if source not in VALID_SOURCES:
            raise ValidationError(
                f"Invalid source '{source}'. Expected one of: {', '.join(VALID_SOURCES)}"
            )
        if status not in VALID_STATUSES:
            raise ValidationError(
                f"Invalid status '{status}'. Expected one of: {', '.join(VALID_STATUSES)}"
            )
        if not task_id or not task_id.strip():
            raise ValidationError("task_id must not be empty.")
        if worker_profile is not None and worker_profile not in VALID_WORKER_PROFILES:
            raise ValidationError(
                f"Invalid worker_profile '{worker_profile}'. Expected one of: {', '.join(VALID_WORKER_PROFILES)}"
            )

        with self._locked(exclusive=True):
            state = self._read_state_unlocked()
            runs = state.get("runs", {})
            if run_id not in runs:
                raise ValidationError(f"Unknown run_id '{run_id}'. Run 'init' first.")
            run_obj = runs[run_id]
            tasks: List[Dict[str, Any]] = run_obj.setdefault("tasks", [])
            now = utc_now_iso()

            target_task: Optional[Dict[str, Any]] = None
            if task_id != "__run__":
                for task in tasks:
                    if task.get("id") == task_id:
                        target_task = task
                        break
                if target_task is None:
                    if require_planned_agy or source not in _AD_HOC_ALLOWED_SOURCES:
                        raise ValidationError(
                            f"Unknown task_id '{task_id}' in run '{run_id}'. "
                            "Writer/agy tasks must be declared in the plan before running."
                        )
                    # Auto-register ad-hoc non-writer progress tasks for Codex/reviewer/system only.
                    target_task = {
                        "id": task_id,
                        "title": task_id,
                        "depends_on": [],
                        "agent": source,
                        "write_scope": [],
                        "gates": [],
                        "status": "queued",
                        "is_writer": False,
                        "worker_profile": DEFAULT_WORKER_PROFILE,
                        "fallback_profile": None,
                        "route_reason": None,
                        "risk_flags": [],
                        "routing_signals": None,
                        "backend": None,
                        "model": None,
                        "conversation_id": None,
                        "current_step": None,
                        "started_at": None,
                        "finished_at": None,
                        "updated_at": now,
                        "duration_seconds": None,
                        "usage": None,
                        "last_message": None,
                        "order": len(tasks),
                    }
                    tasks.append(target_task)

            if target_task is not None and require_planned_agy:
                if target_task.get("agent") != "agy":
                    raise ValidationError(
                        f"Task '{task_id}' has agent '{target_task.get('agent')}', expected 'agy'."
                    )

            if target_task is not None:
                if worker_profile is not None:
                    target_task["worker_profile"] = worker_profile
                if backend is not None and str(backend).strip():
                    clean_backend = redact_text(str(backend).strip(), max_len=64)
                    if clean_backend and clean_backend != REDACTED:
                        target_task["backend"] = clean_backend
                if model is not None and str(model).strip():
                    clean_model = redact_text(str(model).strip(), max_len=120)
                    if clean_model and clean_model != REDACTED:
                        target_task["model"] = clean_model
                elif (
                    worker_profile == DEFAULT_WORKER_PROFILE
                    and source == "agy"
                    and step == "Launch agy"
                    and not (conversation_id and str(conversation_id).strip())
                ):
                    target_task["model"] = None
                elif not target_task.get("model") and source == "agy" and isinstance(details, dict):
                    cand_model = details.get("model")
                    if isinstance(cand_model, str) and cand_model.strip():
                        clean_cand_model = redact_text(cand_model.strip(), max_len=120)
                        if clean_cand_model and clean_cand_model != REDACTED:
                            target_task["model"] = clean_cand_model

                raw_conv = conversation_id
                if raw_conv is None and isinstance(details, dict):
                    candidate = details.get("conversation_id")
                    if isinstance(candidate, str):
                        raw_conv = candidate
                if isinstance(raw_conv, str) and raw_conv.strip():
                    clean_conv = redact_text(raw_conv.strip(), max_len=120)
                    if clean_conv and clean_conv != REDACTED:
                        existing_conv = target_task.get("conversation_id")
                        if not existing_conv or (source == "agy" and clean_conv != existing_conv):
                            target_task["conversation_id"] = clean_conv

            if target_task is not None and update_task_status:
                if status == "running":
                    for dep_id in target_task.get("depends_on") or []:
                        dep_task = next((t for t in tasks if t.get("id") == dep_id), None)
                        dep_status = dep_task.get("status") if dep_task else "missing"
                        if dep_status not in ("passed", "skipped"):
                            raise ValidationError(
                                f"Cannot start task '{task_id}': dependency '{dep_id}' has status "
                                f"'{dep_status}' (must be passed or skipped)."
                            )

                if status == "running" and target_task.get("is_writer"):
                    if disallow_already_running_writer and target_task.get("status") == "running":
                        raise ConcurrencyError(
                            f"Cannot start writer task '{task_id}': writer task '{task_id}' is already running."
                        )
                    active_writers = [
                        t["id"]
                        for t in tasks
                        if t.get("id") != task_id
                        and t.get("status") == "running"
                        and t.get("is_writer")
                    ]
                    if active_writers:
                        raise ConcurrencyError(
                            f"Cannot start writer task '{task_id}': writer task '{active_writers[0]}' is already running."
                        )

                prev_status = target_task.get("status")
                target_task["status"] = status
                target_task["updated_at"] = now
                if status == "running":
                    if target_task.get("started_at") is None:
                        target_task["started_at"] = now
                    if prev_status in TERMINAL_STATUSES:
                        target_task["finished_at"] = None
                elif status in TERMINAL_STATUSES:
                    if target_task.get("started_at") is None:
                        target_task["started_at"] = now
                    target_task["finished_at"] = now

                if step:
                    target_task["current_step"] = redact_text(step, max_len=200)
                if message:
                    target_task["last_message"] = redact_text(message, max_len=400)
                if usage is not None:
                    target_task["usage"] = redact_value(usage)
                if duration_seconds is not None:
                    target_task["duration_seconds"] = duration_seconds

            # Update run summary status and timestamps, respecting explicit terminal __run__ overrides.
            prev_run_status = run_obj.get("status")
            if task_id == "__run__":
                if status in TERMINAL_STATUSES:
                    run_obj["status_override"] = status
                    run_obj["status"] = status
                else:
                    run_obj.pop("status_override", None)
                    computed = compute_run_status(tasks, fallback=status)
                    run_obj["status"] = (
                        status if (status == "running" and computed == "queued") else computed
                    )
            elif run_obj.get("status_override") in TERMINAL_STATUSES:
                run_obj["status"] = run_obj["status_override"]
            else:
                run_obj["status"] = compute_run_status(tasks, fallback=status)

            new_run_status = run_obj["status"]
            run_obj["updated_at"] = now
            if new_run_status == "running":
                if run_obj.get("started_at") is None:
                    run_obj["started_at"] = now
                run_obj["finished_at"] = None
            elif new_run_status in TERMINAL_STATUSES:
                if run_obj.get("started_at") is None:
                    run_obj["started_at"] = now
                if prev_run_status != new_run_status or run_obj.get("finished_at") is None:
                    run_obj["finished_at"] = now
            elif new_run_status == "queued":
                run_obj["finished_at"] = None

            state["active_run_id"] = run_id

            event = self._append_event_unlocked(
                state=state,
                run_id=run_id,
                task_id=task_id,
                source=source,
                status=status,
                message=message,
                details=details,
                step=step,
                kind=kind,
            )
            self._write_state_atomic_unlocked(state)
            return run_obj, event

    def check_can_start_writer(self, run_id: str, task_id: str) -> None:
        """Verify run and planned agy task exist, dependencies are met, and single-writer lock is free."""
        with self._locked(exclusive=False):
            state = self._read_state_unlocked()
            runs = state.get("runs", {})
            if run_id not in runs:
                raise ValidationError(f"Unknown run_id '{run_id}'. Run 'init' first.")
            tasks = runs[run_id].get("tasks", [])
            target = next((t for t in tasks if t.get("id") == task_id), None)
            if target is None:
                raise ValidationError(
                    f"Unknown task_id '{task_id}' in run '{run_id}'. Target task must exist in the plan."
                )
            if target.get("agent") != "agy":
                raise ValidationError(
                    f"Task '{task_id}' has agent '{target.get('agent')}', expected 'agy'."
                )
            for dep_id in target.get("depends_on") or []:
                dep_task = next((t for t in tasks if t.get("id") == dep_id), None)
                dep_status = dep_task.get("status") if dep_task else "missing"
                if dep_status not in ("passed", "skipped"):
                    raise ValidationError(
                        f"Cannot start task '{task_id}': dependency '{dep_id}' has status "
                        f"'{dep_status}' (must be passed or skipped)."
                    )
            if target.get("is_writer"):
                if target.get("status") == "running":
                    raise ConcurrencyError(
                        f"Cannot start writer task '{task_id}': writer task '{task_id}' is already running."
                    )
                active_writers = [
                    t["id"]
                    for t in tasks
                    if t.get("id") != task_id
                    and t.get("status") == "running"
                    and t.get("is_writer")
                ]
                if active_writers:
                    raise ConcurrencyError(
                        f"Cannot start writer task '{task_id}': writer task '{active_writers[0]}' is already running."
                    )

    def resolve_task_worker_profile(
        self,
        run_id: str,
        task_id: str,
        requested_profile: Optional[str] = None,
        conversation_id: Optional[str] = None,
    ) -> str:
        """Resolve worker_profile (CLI -> task.worker_profile -> legacy) and enforce conflict/resume rules."""
        req: Optional[str] = None
        if requested_profile is not None:
            if not isinstance(requested_profile, str):
                raise ValidationError("worker_profile must be a string.")
            req = requested_profile.strip()
            if req not in VALID_WORKER_PROFILES:
                raise ValidationError(
                    f"Invalid worker_profile '{requested_profile}'. "
                    f"Expected one of: {', '.join(VALID_WORKER_PROFILES)}"
                )

        with self._locked(exclusive=False):
            state = self._read_state_unlocked()
            runs = state.get("runs", {})
            if run_id not in runs:
                raise ValidationError(f"Unknown run_id '{run_id}'. Run 'init' first.")
            tasks = runs[run_id].get("tasks", [])
            target = next((t for t in tasks if t.get("id") == task_id), None)
            if target is None:
                raise ValidationError(
                    f"Unknown task_id '{task_id}' in run '{run_id}'. Target task must exist in the plan."
                )
            if target.get("agent") != "agy":
                raise ValidationError(
                    f"Task '{task_id}' has agent '{target.get('agent')}', expected 'agy'."
                )
            raw_task_profile = target.get("worker_profile")
            task_profile = (
                str(raw_task_profile).strip()
                if isinstance(raw_task_profile, str) and raw_task_profile.strip()
                else DEFAULT_WORKER_PROFILE
            )
            if task_profile not in VALID_WORKER_PROFILES:
                raise ValidationError(
                    f"Task '{task_id}' has invalid stored worker_profile '{task_profile}'."
                )

        if req is not None and task_profile != DEFAULT_WORKER_PROFILE and req != task_profile:
            raise ValidationError(
                f"Explicit worker_profile '{req}' conflicts with task '{task_id}' "
                f"configured worker_profile '{task_profile}'."
            )

        resolved = req if req is not None else (task_profile or DEFAULT_WORKER_PROFILE)
        is_resuming = bool(conversation_id is not None and str(conversation_id).strip())
        if is_resuming and resolved != task_profile:
            raise ValidationError(
                f"Cannot resume conversation for task '{task_id}' with worker_profile "
                f"'{resolved}': task stored worker_profile is '{task_profile}'."
            )
        return resolved

    @staticmethod
    def validate_health_fallback(
        from_profile: str,
        to_profile: Optional[str],
        conversation_id: Optional[str] = None,
    ) -> str:
        """Enforce one-way health fallback: only workbuddy_flash -> gemini4_high|gemini4_xhigh, never on resume."""
        if conversation_id is not None and str(conversation_id).strip():
            raise ValidationError(
                "Cannot fall back across worker profiles while resuming a conversation."
            )
        if from_profile != WORKBUDDY_WORKER_PROFILE:
            raise ValidationError(
                f"Health fallback is only allowed from '{WORKBUDDY_WORKER_PROFILE}', not '{from_profile}'."
            )
        if not isinstance(to_profile, str) or to_profile.strip() not in ALLOWED_HEALTH_FALLBACK_PROFILES:
            raise ValidationError(
                f"Forbidden health fallback target '{to_profile}'. "
                f"Allowed targets from '{WORKBUDDY_WORKER_PROFILE}': {', '.join(ALLOWED_HEALTH_FALLBACK_PROFILES)}."
            )
        return to_profile.strip()

    def get_task_fallback_profile(self, run_id: str, task_id: str) -> Optional[str]:
        """Return the configured fallback_profile for a planned task (or None)."""
        with self._locked(exclusive=False):
            state = self._read_state_unlocked()
            runs = state.get("runs", {})
            if run_id not in runs:
                raise ValidationError(f"Unknown run_id '{run_id}'. Run 'init' first.")
            tasks = runs[run_id].get("tasks", [])
            target = next((t for t in tasks if t.get("id") == task_id), None)
            if target is None:
                raise ValidationError(
                    f"Unknown task_id '{task_id}' in run '{run_id}'. Target task must exist in the plan."
                )
            raw_fallback = target.get("fallback_profile")
            if isinstance(raw_fallback, str) and raw_fallback.strip():
                return raw_fallback.strip()
            return None

    def apply_health_fallback(
        self,
        run_id: str,
        task_id: str,
        *,
        from_profile: str,
        to_profile: str,
        health_category: str,
        health_message: str,
        backend: str,
        model: Optional[str] = None,
        health_status_code: Optional[int] = None,
        conversation_id: Optional[str] = None,
    ) -> Tuple[Dict[str, Any], Dict[str, Any]]:
        """Safely transition a task's active profile on WorkBuddy health failure and record a warning event."""
        resolved_target = self.validate_health_fallback(
            from_profile=from_profile,
            to_profile=to_profile,
            conversation_id=conversation_id,
        )
        safe_category = redact_text(str(health_category or "unknown").strip(), max_len=64) or "unknown"
        safe_msg = redact_text(str(health_message or "").strip(), max_len=240)
        safe_backend = redact_text(str(backend).strip(), max_len=64)
        safe_model = redact_text(str(model).strip(), max_len=120) if model else None
        if safe_model == REDACTED:
            safe_model = None

        with self._locked(exclusive=True):
            state = self._read_state_unlocked()
            runs = state.get("runs", {})
            if run_id not in runs:
                raise ValidationError(f"Unknown run_id '{run_id}'. Run 'init' first.")
            run_obj = runs[run_id]
            tasks: List[Dict[str, Any]] = run_obj.get("tasks", [])
            target_task = next((t for t in tasks if t.get("id") == task_id), None)
            if target_task is None:
                raise ValidationError(
                    f"Unknown task_id '{task_id}' in run '{run_id}'. Target task must exist in the plan."
                )
            if target_task.get("agent") != "agy":
                raise ValidationError(
                    f"Task '{task_id}' has agent '{target_task.get('agent')}', expected 'agy'."
                )
            if target_task.get("is_writer"):
                if target_task.get("status") == "running":
                    raise ConcurrencyError(
                        f"Cannot start writer task '{task_id}': writer task '{task_id}' is already running."
                    )
                active_writers = [
                    t["id"]
                    for t in tasks
                    if t.get("id") != task_id
                    and t.get("status") == "running"
                    and t.get("is_writer")
                ]
                if active_writers:
                    raise ConcurrencyError(
                        f"Cannot start writer task '{task_id}': writer task '{active_writers[0]}' is already running."
                    )

            now = utc_now_iso()
            target_task["worker_profile"] = resolved_target
            target_task["fallback_from"] = from_profile
            target_task["health_failure_category"] = safe_category
            target_task["backend"] = safe_backend
            target_task["model"] = safe_model
            target_task["updated_at"] = now

            event_details: Dict[str, Any] = {
                "worker_profile": resolved_target,
                "resolved_profile": resolved_target,
                "fallback_from": from_profile,
                "health_category": safe_category,
                "backend": safe_backend,
            }
            if safe_model:
                event_details["model"] = safe_model
            if safe_msg:
                event_details["health_message"] = safe_msg
            if health_status_code is not None:
                event_details["health_status_code"] = health_status_code

            event = self._append_event_unlocked(
                state=state,
                run_id=run_id,
                task_id=task_id,
                source="agy",
                status=str(target_task.get("status") or "queued"),
                kind="warning",
                step="Health fallback",
                message=(
                    f"⚠ WorkBuddy health preflight failed ({safe_category}); "
                    f"falling back {from_profile} -> {resolved_target}"
                ),
                details=event_details,
            )
            self._write_state_atomic_unlocked(state)
            return run_obj, event

    def _read_events_unlocked(
        self,
        run_id: Optional[str] = None,
        after_seq: int = 0,
        limit: Optional[int] = None,
    ) -> List[Dict[str, Any]]:
        if not self.events_path.exists():
            return []
        events: List[Dict[str, Any]] = []
        with open(self.events_path, "r", encoding="utf-8") as handle:
            for raw_line in handle:
                line = raw_line.strip()
                if not line:
                    continue
                try:
                    evt = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if not isinstance(evt, dict):
                    continue
                seq = int(evt.get("seq", 0))
                if seq <= after_seq:
                    continue
                if run_id and evt.get("run_id") != run_id:
                    continue
                events.append(evt)
        if limit is not None and limit > 0 and len(events) > limit:
            return events[-limit:]
        return events

    def read_events(
        self,
        run_id: Optional[str] = None,
        after_seq: int = 0,
        limit: Optional[int] = None,
    ) -> List[Dict[str, Any]]:
        """Read normalized events from events.jsonl with optional run/sequence filtering."""
        if not self.events_path.exists():
            return []
        with self._locked(exclusive=False):
            return self._read_events_unlocked(run_id=run_id, after_seq=after_seq, limit=limit)

    def load_snapshot(
        self,
        requested_run_id: Optional[str] = None,
        default_run_id: Optional[str] = None,
        after_seq: Optional[int] = None,
        event_limit: int = 200,
    ) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
        """Read state and matching events atomically under a single shared lock."""
        with self._locked(exclusive=False):
            state = self._read_state_unlocked()
            runs_map: Dict[str, Dict[str, Any]] = state.get("runs", {})
            selected_id = requested_run_id or default_run_id or state.get("active_run_id")
            if selected_id and selected_id not in runs_map:
                selected_id = None
            if selected_id is None and runs_map:
                latest = max(runs_map.values(), key=lambda r: r.get("updated_at", ""))
                selected_id = latest.get("run_id")

            selected_run = runs_map.get(selected_id) if selected_id else None
            runs_summary: List[Dict[str, Any]] = []
            for run_item in sorted(
                runs_map.values(),
                key=lambda r: r.get("created_at", ""),
                reverse=True,
            ):
                tasks = run_item.get("tasks", [])
                runs_summary.append(
                    {
                        "run_id": run_item.get("run_id"),
                        "title": run_item.get("title"),
                        "status": run_item.get("status"),
                        "created_at": run_item.get("created_at"),
                        "updated_at": run_item.get("updated_at"),
                        "task_count": len(tasks),
                    }
                )

            events = (
                self._read_events_unlocked(run_id=selected_id, limit=event_limit)
                if selected_id
                else []
            )
            delta_events = (
                self._read_events_unlocked(run_id=selected_id, after_seq=after_seq)
                if (selected_id and after_seq is not None)
                else []
            )

            snapshot = {
                "active_run_id": state.get("active_run_id"),
                "default_run_id": default_run_id,
                "selected_run_id": selected_id,
                "run": selected_run,
                "runs": runs_summary,
                "events": events,
                "last_seq": int(state.get("last_seq", 0)),
                "server_time": utc_now_iso(),
            }
            return snapshot, delta_events

    def build_checkpoint(self, run_id: str, event_limit: int = 20) -> Dict[str, Any]:
        """Build a concise, redacted context-recovery checkpoint for a run."""
        with self._locked(exclusive=False):
            state = self._read_state_unlocked()
            runs = state.get("runs", {})
            if run_id not in runs:
                raise ValidationError(f"Unknown run_id '{run_id}'.")
            run_obj = runs[run_id]
            all_events = self._read_events_unlocked(run_id=run_id)

        tasks = sorted(run_obj.get("tasks", []), key=lambda t: t.get("order", 0))
        task_by_id = {t.get("id"): t for t in tasks if t.get("id")}

        counts: Dict[str, int] = {s: 0 for s in VALID_STATUSES}
        for t in tasks:
            st = str(t.get("status") or "queued")
            counts[st] = counts.get(st, 0) + 1
        counts["total"] = len(tasks)

        task_commits: Dict[str, List[str]] = {}
        task_conversations: Dict[str, str] = {}
        task_profiles: Dict[str, Dict[str, Optional[str]]] = {}
        for t in tasks:
            tid = t.get("id")
            conv = t.get("conversation_id")
            if tid and isinstance(conv, str) and conv.strip():
                clean_conv = redact_text(conv.strip(), max_len=120)
                if clean_conv != REDACTED:
                    task_conversations[tid] = clean_conv
            if tid:
                prof = t.get("worker_profile") or DEFAULT_WORKER_PROFILE
                backend_val = (
                    redact_text(str(t["backend"]), max_len=64) if t.get("backend") else None
                )
                model_val = redact_text(str(t["model"]), max_len=120) if t.get("model") else None
                if (
                    t.get("agent") == "agy"
                    or prof != DEFAULT_WORKER_PROFILE
                    or backend_val
                    or model_val
                    or t.get("fallback_from")
                ):
                    profile_entry: Dict[str, Optional[str]] = {
                        "worker_profile": str(prof),
                        "backend": backend_val,
                        "model": model_val,
                    }
                    if t.get("fallback_from"):
                        profile_entry["fallback_from"] = redact_text(
                            str(t["fallback_from"]), max_len=40
                        )
                    if t.get("health_failure_category"):
                        profile_entry["health_failure_category"] = redact_text(
                            str(t["health_failure_category"]), max_len=64
                        )
                    task_profiles[str(tid)] = profile_entry

        latest_run_blocker_msg: Optional[str] = None
        for evt in all_events:
            tid = evt.get("task_id")
            details = evt.get("details") if isinstance(evt.get("details"), dict) else {}
            if tid == "__run__" and evt.get("status") in ("failed", "blocked"):
                latest_run_blocker_msg = redact_text(str(evt.get("message") or ""), max_len=300)
            if tid and tid != "__run__":
                conv = details.get("conversation_id")
                if isinstance(conv, str) and conv.strip() and tid not in task_conversations:
                    clean_conv = redact_text(conv.strip(), max_len=120)
                    if clean_conv != REDACTED:
                        task_conversations[tid] = clean_conv
                for commit_key in ("commit", "commit_sha", "sha", "commits"):
                    raw_val = details.get(commit_key)
                    if raw_val is None:
                        continue
                    candidates = raw_val if isinstance(raw_val, list) else [raw_val]
                    for cand in candidates:
                        c_str = redact_text(str(cand).strip(), max_len=80)
                        if c_str and c_str != REDACTED:
                            bucket = task_commits.setdefault(tid, [])
                            if c_str not in bucket:
                                bucket.append(c_str)

        current_tasks: List[Dict[str, Any]] = []
        next_tasks: List[Dict[str, Any]] = []
        open_blockers: List[Dict[str, Any]] = []

        if run_obj.get("status") in ("failed", "blocked"):
            open_blockers.append(
                {
                    "scope": "run",
                    "task_id": "__run__",
                    "status": run_obj.get("status"),
                    "message": latest_run_blocker_msg
                    or f"Run status is {run_obj.get('status')}",
                }
            )

        for t in tasks:
            tid = str(t.get("id"))
            st = str(t.get("status") or "queued")
            deps = list(t.get("depends_on") or [])
            prof = t.get("worker_profile") or DEFAULT_WORKER_PROFILE
            backend_val = redact_text(str(t["backend"]), max_len=64) if t.get("backend") else None
            model_val = redact_text(str(t["model"]), max_len=120) if t.get("model") else None
            if st == "running":
                current_tasks.append(
                    {
                        "id": tid,
                        "title": redact_text(str(t.get("title") or tid), max_len=200),
                        "agent": t.get("agent"),
                        "is_writer": bool(t.get("is_writer")),
                        "worker_profile": prof,
                        "backend": backend_val,
                        "model": model_val,
                        "current_step": t.get("current_step"),
                        "last_message": t.get("last_message"),
                        "conversation_id": task_conversations.get(tid),
                        "started_at": t.get("started_at"),
                    }
                )
            elif st in ("failed", "blocked"):
                blocker_entry: Dict[str, Any] = {
                    "scope": "task",
                    "task_id": tid,
                    "title": redact_text(str(t.get("title") or tid), max_len=200),
                    "status": st,
                    "current_step": t.get("current_step"),
                    "message": t.get("last_message") or f"Task {tid} is {st}",
                }
                if t.get("agent") == "agy" or prof != DEFAULT_WORKER_PROFILE or backend_val or model_val:
                    blocker_entry["worker_profile"] = prof
                    if backend_val:
                        blocker_entry["backend"] = backend_val
                    if model_val:
                        blocker_entry["model"] = model_val
                open_blockers.append(blocker_entry)
            elif st == "queued":
                dep_statuses = {
                    dep: (task_by_id[dep].get("status") if dep in task_by_id else "missing")
                    for dep in deps
                }
                if all(ds in ("passed", "skipped") for ds in dep_statuses.values()):
                    next_tasks.append(
                        {
                            "id": tid,
                            "title": redact_text(str(t.get("title") or tid), max_len=200),
                            "agent": t.get("agent"),
                            "is_writer": bool(t.get("is_writer")),
                            "worker_profile": prof,
                            "depends_on": deps,
                        }
                    )
                else:
                    blocking_deps = [
                        {"id": dep, "status": ds}
                        for dep, ds in dep_statuses.items()
                        if ds in ("failed", "blocked", "missing")
                    ]
                    if blocking_deps:
                        open_blockers.append(
                            {
                                "scope": "dependency",
                                "task_id": tid,
                                "status": "waiting_on_blocker",
                                "blocked_by": blocking_deps,
                            }
                        )

        recent_slice = all_events[-event_limit:] if event_limit > 0 else []
        recent_events = [
            {
                "seq": e.get("seq"),
                "timestamp": e.get("timestamp"),
                "task_id": e.get("task_id"),
                "source": e.get("source"),
                "status": e.get("status"),
                "kind": e.get("kind"),
                "step": e.get("step"),
                "message": redact_text(str(e.get("message") or ""), max_len=300),
            }
            for e in recent_slice
        ]

        return {
            "schema_version": 1,
            "generated_at": utc_now_iso(),
            "run_id": run_obj.get("run_id"),
            "title": redact_text(str(run_obj.get("title") or ""), max_len=240),
            "status": run_obj.get("status"),
            "status_override": run_obj.get("status_override"),
            "created_at": run_obj.get("created_at"),
            "updated_at": run_obj.get("updated_at"),
            "started_at": run_obj.get("started_at"),
            "finished_at": run_obj.get("finished_at"),
            "last_seq": int(state.get("last_seq", 0)),
            "counts": counts,
            "current_tasks": current_tasks,
            "next_tasks": next_tasks,
            "task_commits": task_commits,
            "task_conversation_ids": task_conversations,
            "task_profiles": task_profiles,
            "open_blockers": open_blockers,
            "recent_events": recent_events,
        }

    def write_checkpoint(
        self,
        run_id: str,
        output_path: Optional[Path] = None,
        event_limit: int = 20,
    ) -> Tuple[Path, Path, Dict[str, Any]]:
        """Persist JSON and Markdown context-recovery checkpoints atomically."""
        checkpoint = self.build_checkpoint(run_id, event_limit=event_limit)
        if output_path is None:
            safe_run = self._safe_path_segment(run_id)
            json_path = self.checkpoints_dir / f"{safe_run}.json"
            md_path = self.checkpoints_dir / f"{safe_run}.md"
        else:
            out = Path(output_path)
            if out.suffix.lower() == ".md":
                md_path = out
                json_path = out.with_suffix(".json")
            else:
                json_path = out
                md_path = out.with_suffix(".md") if out.suffix else Path(f"{out}.md")

        for target_path, content in (
            (json_path, json.dumps(checkpoint, indent=2, ensure_ascii=False) + "\n"),
            (md_path, format_checkpoint_markdown(checkpoint)),
        ):
            target_path.parent.mkdir(parents=True, exist_ok=True)
            tmp_name = f".{target_path.name}.tmp.{os.getpid()}.{threading.get_ident()}"
            tmp_path = target_path.parent / tmp_name
            with open(tmp_path, "w", encoding="utf-8") as handle:
                handle.write(content)
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(tmp_path, target_path)

        return json_path, md_path, checkpoint

    def get_run(self, run_id: Optional[str] = None) -> Optional[Dict[str, Any]]:
        """Return a specific run, or the active/latest run if run_id is omitted."""
        state = self.load_state()
        runs = state.get("runs", {})
        if not runs:
            return None
        if run_id:
            return runs.get(run_id)
        active_id = state.get("active_run_id")
        if active_id and active_id in runs:
            return runs[active_id]
        # Fallback to most recently updated run
        return max(runs.values(), key=lambda r: r.get("updated_at", ""))
