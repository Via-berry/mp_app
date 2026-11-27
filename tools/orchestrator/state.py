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

VALID_SOURCES = ("codex", "codex-subagent", "agy", "reviewer", "system")
VALID_STATUSES = ("queued", "running", "passed", "failed", "blocked", "skipped")
TERMINAL_STATUSES = frozenset({"passed", "failed", "blocked", "skipped"})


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


def _validate_and_order_plan(plan_data: Dict[str, Any]) -> List[Dict[str, Any]]:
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

        now = utc_now_iso()
        normalized_task: Dict[str, Any] = {
            "id": task_id,
            "title": redact_text(str(item["title"])),
            "depends_on": [str(dep).strip() for dep in depends_on if str(dep).strip()],
            "agent": str(item["agent"]).strip() or "agy",
            "write_scope": (
                [redact_text(str(s)) for s in write_scope]
                if isinstance(write_scope, list)
                else ([redact_text(write_scope)] if write_scope.strip() else [])
            ),
            "gates": [redact_text(str(g)) for g in gates],
            "status": status,
            "is_writer": is_writer_task(item),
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
            "details": redact_value(details, max_str_len=2000) if details is not None else {},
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
            tasks = _validate_and_order_plan(plan_data)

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
                    # Auto-register ad-hoc tasks when no plan pre-declared them.
                    target_task = {
                        "id": task_id,
                        "title": task_id,
                        "depends_on": [],
                        "agent": source,
                        "write_scope": [],
                        "gates": [],
                        "status": "queued",
                        "is_writer": False,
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

            if target_task is not None:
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
                if status == "running" and target_task.get("is_writer"):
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

            # Update run summary status and timestamps.
            if task_id == "__run__" and not tasks:
                run_obj["status"] = status
            else:
                run_obj["status"] = compute_run_status(tasks, fallback=status)

            run_obj["updated_at"] = now
            if run_obj["status"] == "running" and run_obj.get("started_at") is None:
                run_obj["started_at"] = now
            elif run_obj["status"] in TERMINAL_STATUSES:
                if run_obj.get("started_at") is None:
                    run_obj["started_at"] = now
                run_obj["finished_at"] = now
            elif run_obj["status"] == "running":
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
        """Verify run and task exist and starting task_id does not violate single-writer lock."""
        with self._locked(exclusive=False):
            state = self._read_state_unlocked()
            runs = state.get("runs", {})
            if run_id not in runs:
                raise ValidationError(f"Unknown run_id '{run_id}'. Run 'init' first.")
            tasks = runs[run_id].get("tasks", [])
            target = next((t for t in tasks if t.get("id") == task_id), None)
            if target is not None and target.get("is_writer"):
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

    def read_events(
        self,
        run_id: Optional[str] = None,
        after_seq: int = 0,
        limit: Optional[int] = None,
    ) -> List[Dict[str, Any]]:
        """Read normalized events from events.jsonl with optional run/sequence filtering."""
        if not self.events_path.exists():
            return []
        events: List[Dict[str, Any]] = []
        with self._locked(exclusive=False):
            if not self.events_path.exists():
                return []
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
