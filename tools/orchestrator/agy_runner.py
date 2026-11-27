"""Subprocess runner and stream-json event normalizer for Antigravity CLI (agy)."""

from __future__ import annotations

import json
import os
import subprocess
import threading
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from .redaction import redact_text, redact_value
from .state import StateStore, ValidationError

DEFAULT_AGY_BIN = "/opt/homebrew/bin/agy"
VALID_MODES = ("accept-edits", "auto", "plan")
VALID_EFFORTS = ("low", "medium", "high", "xhigh", "max")

_REASONING_KEYWORDS = ("think", "thought", "reason")
_ACTIVE_STATES = frozenset({"ACTIVE", "RUNNING", "IN_PROGRESS", "STARTED", "PENDING"})
_DONE_STATES = frozenset({"DONE", "COMPLETED", "SUCCESS", "SUCCEEDED", "FINISHED"})
_ERROR_STATES = frozenset({"FAILED", "ERROR", "FAILURE", "CANCELLED", "CANCELED", "TIMEOUT"})


def resolve_agy_binary() -> str:
    """Return the agy binary path from MOVIEPILOT_AGY or the default Homebrew path."""
    override = os.environ.get("MOVIEPILOT_AGY", "").strip()
    return override if override else DEFAULT_AGY_BIN


def format_print_timeout(timeout_value: Optional[str]) -> Optional[str]:
    """Normalize --print-timeout into an agy-compatible duration string."""
    if timeout_value is None:
        return None
    raw = str(timeout_value).strip()
    if not raw:
        return None
    if raw == "0":
        return "0"
    if raw.isdigit():
        return f"{raw}s"
    return raw


def build_agy_command(
    prompt_text: str,
    mode: str = "auto",
    effort: str = "medium",
    schema_path: Optional[str] = None,
    allow_all_tools: bool = False,
    print_timeout: Optional[str] = "0",
    agy_bin: Optional[str] = None,
) -> List[str]:
    """Build the argv list for invoking agy in stream-json print mode."""
    if mode not in VALID_MODES:
        raise ValidationError(
            f"Invalid agy mode '{mode}'. Expected one of: {', '.join(VALID_MODES)}"
        )
    if effort and effort not in VALID_EFFORTS:
        raise ValidationError(
            f"Invalid agy effort '{effort}'. Expected one of: {', '.join(VALID_EFFORTS)}"
        )

    binary = agy_bin or resolve_agy_binary()
    cmd: List[str] = [
        binary,
        "-p",
        prompt_text,
        "--mode",
        mode,
        "--output-format",
        "stream-json",
    ]
    if schema_path:
        cmd.extend(["--json-schema", str(schema_path)])
    if effort:
        cmd.extend(["--effort", effort])
    if allow_all_tools:
        cmd.append("--dangerously-skip-permissions")
    formatted_timeout = format_print_timeout(print_timeout)
    if formatted_timeout is not None:
        cmd.extend(["--print-timeout", formatted_timeout])
    return cmd


def _safe_float(value: Any) -> Optional[float]:
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return float(value)
    return None


def _sanitize_usage(usage: Any) -> Optional[Dict[str, Any]]:
    if not isinstance(usage, dict):
        return None
    cleaned = redact_value(usage)
    return cleaned if isinstance(cleaned, dict) else None


def normalize_agy_line(raw_line: str) -> Optional[Dict[str, Any]]:
    """Normalize a single line of agy stream-json output into a safe operational event dict.

    Returns None for blank lines. Never exposes hidden reasoning/chain-of-thought text.
    """
    stripped = raw_line.strip()
    if not stripped:
        return None

    try:
        payload = json.loads(stripped)
    except json.JSONDecodeError as exc:
        return {
            "kind": "warning",
            "status": "running",
            "step": "Parse stream output",
            "message": "Skipped malformed stream-json line",
            "details": {
                "error": redact_text(str(exc), max_len=160),
                "preview": redact_text(stripped, max_len=120),
            },
            "usage": None,
            "duration_seconds": None,
            "is_terminal_result": False,
            "coalesce_kind": None,
        }

    if not isinstance(payload, dict):
        return {
            "kind": "warning",
            "status": "running",
            "step": "Parse stream output",
            "message": f"Skipped non-object stream-json payload ({type(payload).__name__})",
            "details": {"preview": redact_text(stripped, max_len=120)},
            "usage": None,
            "duration_seconds": None,
            "is_terminal_result": False,
            "coalesce_kind": None,
        }

    event_type = str(payload.get("event") or payload.get("type") or "unknown").strip().lower()

    if event_type == "init":
        details: Dict[str, Any] = {}
        for key in ("session_id", "conversation_id", "model", "mode", "workspace"):
            if key in payload and payload[key] is not None:
                details[key] = redact_value(payload[key], max_str_len=200)
        model_label = details.get("model")
        msg = f"▶ Session initialized (model: {model_label})" if model_label else "▶ Session initialized"
        return {
            "kind": "milestone",
            "status": "running",
            "step": "Initialize agy session",
            "message": msg,
            "details": details,
            "usage": None,
            "duration_seconds": None,
            "is_terminal_result": False,
            "coalesce_kind": None,
        }

    if event_type == "step_update":
        su = payload.get("step_update")
        if not isinstance(su, dict):
            su = payload
        raw_state = su.get("state") if su.get("state") is not None else payload.get("state")
        state = str(raw_state or "").strip().upper()
        raw_step_type = (
            su.get("step_type") if su.get("step_type") is not None else payload.get("step_type")
        )
        step_type = str(raw_step_type or "").strip()
        tool_name = su.get("tool_name") if su.get("tool_name") is not None else payload.get("tool_name")
        text_delta = su.get("text_delta") if "text_delta" in su else payload.get("text_delta")
        duration = _safe_float(
            su.get("duration_seconds") if "duration_seconds" in su else payload.get("duration_seconds")
        )
        usage = _sanitize_usage(su.get("usage") if "usage" in su else payload.get("usage"))

        step_type_lower = step_type.lower()
        dur_suffix = f" ({duration:.2f}s)" if duration is not None else ""

        # Suppress hidden reasoning / chain-of-thought content completely.
        if any(kw in step_type_lower for kw in _REASONING_KEYWORDS):
            if state in _DONE_STATES:
                msg = f"✓ Planning/reasoning step complete{dur_suffix}"
                coalesce_kind = None
            elif state in _ERROR_STATES:
                msg = f"✗ Planning/reasoning step failed{dur_suffix}"
                coalesce_kind = None
            else:
                msg = "▶ Planning/reasoning step active"
                coalesce_kind = "reasoning_active"
            safe_details: Dict[str, Any] = {"step_type": redact_text(step_type, max_len=80)}
            if state:
                safe_details["state"] = state
            if duration is not None:
                safe_details["duration_seconds"] = duration
            if usage is not None:
                safe_details["usage"] = usage
            return {
                "kind": "step",
                "status": "running",
                "step": "Planning",
                "message": msg,
                "details": safe_details,
                "usage": usage,
                "duration_seconds": duration,
                "is_terminal_result": False,
                "coalesce_kind": coalesce_kind,
            }

        if tool_name is not None and str(tool_name).strip():
            clean_tool = redact_text(str(tool_name).strip(), max_len=100)
            if state in _DONE_STATES:
                msg = f"✓ Completed tool: {clean_tool}{dur_suffix}"
            elif state in _ERROR_STATES:
                msg = f"✗ Tool error: {clean_tool}{dur_suffix}"
            elif state in _ACTIVE_STATES or not state:
                msg = f"▶ Running tool: {clean_tool}"
            else:
                msg = f"• Tool {clean_tool}: {state}"
            tool_details: Dict[str, Any] = {
                "tool_name": clean_tool,
                "state": state or "ACTIVE",
            }
            if step_type:
                tool_details["step_type"] = redact_text(step_type, max_len=80)
            if duration is not None:
                tool_details["duration_seconds"] = duration
            if usage is not None:
                tool_details["usage"] = usage
            return {
                "kind": "step",
                "status": "running",
                "step": f"Tool: {clean_tool}",
                "message": msg,
                "details": tool_details,
                "usage": usage,
                "duration_seconds": duration,
                "is_terminal_result": False,
                "coalesce_kind": None,
            }

        # Non-reasoning text or generic step_update
        step_label = redact_text(step_type or "Assistant output", max_len=100)
        preview = ""
        if isinstance(text_delta, str) and text_delta.strip():
            preview = redact_text(text_delta.strip().replace("\n", " "), max_len=140)

        if state in _DONE_STATES:
            msg = f"✓ Completed step: {step_label}{dur_suffix}"
            coalesce_kind = None
        elif state in _ERROR_STATES:
            msg = f"✗ Step failed: {step_label}{dur_suffix}"
            coalesce_kind = None
        elif preview:
            msg = f"▶ {step_label}: {preview}"
            coalesce_kind = "text_delta" if state in _ACTIVE_STATES or not state else None
        else:
            msg = f"▶ {step_label} ({state or 'ACTIVE'})"
            coalesce_kind = None

        text_details: Dict[str, Any] = {}
        if step_type:
            text_details["step_type"] = redact_text(step_type, max_len=80)
        if state:
            text_details["state"] = state
        if preview:
            text_details["preview"] = preview
        if duration is not None:
            text_details["duration_seconds"] = duration
        if usage is not None:
            text_details["usage"] = usage

        return {
            "kind": "step",
            "status": "running",
            "step": step_label,
            "message": msg,
            "details": text_details,
            "usage": usage,
            "duration_seconds": duration,
            "is_terminal_result": False,
            "coalesce_kind": coalesce_kind,
            "raw_text_delta": redact_text(text_delta, max_len=300) if isinstance(text_delta, str) else "",
        }

    if event_type == "result":
        res = payload.get("result")
        if not isinstance(res, dict):
            res = payload
        raw_status = res.get("status") if res.get("status") is not None else payload.get("status")
        res_status = str(raw_status or "success").strip().lower()
        duration = _safe_float(
            res.get("duration_seconds") if "duration_seconds" in res else payload.get("duration_seconds")
        )
        usage = _sanitize_usage(res.get("usage") if "usage" in res else payload.get("usage"))
        response = res.get("response") if "response" in res else payload.get("response")

        is_failure = res_status in {"error", "failed", "failure", "timeout", "cancelled", "canceled"}
        norm_status = "failed" if is_failure else "passed"
        dur_suffix = f" ({duration:.2f}s)" if duration is not None else ""
        icon = "✗" if is_failure else "✓"
        msg = f"{icon} agy result: {res_status}{dur_suffix}"

        res_details: Dict[str, Any] = {"result_status": res_status}
        if duration is not None:
            res_details["duration_seconds"] = duration
        if usage is not None:
            res_details["usage"] = usage
        if response is not None:
            if isinstance(response, (dict, list)):
                res_details["response_preview"] = redact_value(response, max_str_len=400)
            else:
                res_details["response_preview"] = redact_text(str(response), max_len=400)

        return {
            "kind": "result",
            "status": norm_status,
            "step": "Finalize result",
            "message": msg,
            "details": res_details,
            "usage": usage,
            "duration_seconds": duration,
            "is_terminal_result": True,
            "coalesce_kind": None,
        }

    # Unknown structured event fallback: keep safe operational summary only.
    safe_payload = {
        k: redact_value(v, max_str_len=200)
        for k, v in payload.items()
        if str(k).lower() not in {"thinking", "thought", "reasoning"}
    }
    return {
        "kind": "milestone",
        "status": "running",
        "step": f"Event: {redact_text(event_type, max_len=80)}",
        "message": f"• Stream event: {redact_text(event_type, max_len=80)}",
        "details": safe_payload,
        "usage": _sanitize_usage(payload.get("usage")),
        "duration_seconds": _safe_float(payload.get("duration_seconds")),
        "is_terminal_result": False,
        "coalesce_kind": None,
    }


def run_agy_task(
    store: StateStore,
    run_id: str,
    task_id: str,
    prompt_file: Path,
    schema_path: Optional[Path] = None,
    mode: str = "auto",
    effort: str = "medium",
    allow_all_tools: bool = False,
    print_timeout: str = "0",
    cwd: Optional[Path] = None,
) -> Tuple[int, Dict[str, Any]]:
    """Execute agy for a task, stream NDJSON logs, and emit live normalized events."""
    prompt_path = Path(prompt_file)
    if not prompt_path.exists():
        raise ValidationError(f"Prompt file not found: {prompt_path}")
    prompt_text = prompt_path.read_text(encoding="utf-8")
    if not prompt_text.strip():
        raise ValidationError(f"Prompt file is empty: {prompt_path}")

    resolved_schema: Optional[str] = None
    if schema_path is not None:
        sp = Path(schema_path)
        if not sp.exists():
            raise ValidationError(f"Schema file not found: {sp}")
        resolved_schema = str(sp)

    store.check_can_start_writer(run_id, task_id)
    cmd = build_agy_command(
        prompt_text=prompt_text,
        mode=mode,
        effort=effort,
        schema_path=resolved_schema,
        allow_all_tools=allow_all_tools,
        print_timeout=print_timeout,
    )

    ndjson_path, stderr_path = store.task_log_paths(run_id, task_id)
    store.record_event(
        run_id=run_id,
        task_id=task_id,
        source="agy",
        status="running",
        kind="milestone",
        step="Launch agy",
        message=f"▶ Launching agy (mode={mode}, effort={effort})",
        details={
            "mode": mode,
            "effort": effort,
            "allow_all_tools": bool(allow_all_tools),
            "has_schema": resolved_schema is not None,
        },
    )

    stderr_tail: List[str] = []
    stderr_lock = threading.Lock()

    try:
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=str(cwd) if cwd is not None else None,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
        )
    except OSError as exc:
        run_obj, _ = store.record_event(
            run_id=run_id,
            task_id=task_id,
            source="agy",
            status="failed",
            kind="error",
            step="Launch agy",
            message=f"✗ Failed to launch agy binary: {redact_text(str(exc), max_len=240)}",
            details={"binary": cmd[0], "error": redact_text(str(exc), max_len=240)},
        )
        return 127, run_obj

    def _drain_stderr() -> None:
        assert proc.stderr is not None
        with open(stderr_path, "a", encoding="utf-8") as err_handle:
            for line in iter(proc.stderr.readline, ""):
                err_handle.write(line)
                err_handle.flush()
                clean = redact_text(line.rstrip("\r\n"), max_len=300)
                if clean:
                    with stderr_lock:
                        stderr_tail.append(clean)
                        if len(stderr_tail) > 15:
                            del stderr_tail[0]

    stderr_thread = threading.Thread(target=_drain_stderr, daemon=True)
    stderr_thread.start()

    last_reasoning_emitted = False
    text_buffer: List[str] = []
    text_buffer_step = "Assistant output"
    final_result_event: Optional[Dict[str, Any]] = None

    def _flush_text_buffer() -> None:
        nonlocal text_buffer
        if not text_buffer:
            return
        combined = redact_text("".join(text_buffer).strip().replace("\n", " "), max_len=180)
        text_buffer = []
        if not combined:
            return
        store.record_event(
            run_id=run_id,
            task_id=task_id,
            source="agy",
            status="running",
            kind="step",
            step=text_buffer_step,
            message=f"▶ {text_buffer_step}: {combined}",
            details={"preview": combined},
        )

    assert proc.stdout is not None
    with open(ndjson_path, "a", encoding="utf-8") as raw_handle:
        for raw_line in iter(proc.stdout.readline, ""):
            raw_handle.write(raw_line)
            raw_handle.flush()

            norm = normalize_agy_line(raw_line)
            if norm is None:
                continue

            ckind = norm.get("coalesce_kind")
            if ckind == "reasoning_active":
                _flush_text_buffer()
                if last_reasoning_emitted:
                    continue
                last_reasoning_emitted = True
            else:
                last_reasoning_emitted = False

            if ckind == "text_delta":
                delta = norm.get("raw_text_delta") or ""
                text_buffer_step = norm.get("step") or "Assistant output"
                if delta:
                    text_buffer.append(delta)
                joined = "".join(text_buffer)
                if "\n" in joined or len(joined) >= 120:
                    _flush_text_buffer()
                continue

            _flush_text_buffer()

            if norm.get("is_terminal_result"):
                final_result_event = norm
                continue

            store.record_event(
                run_id=run_id,
                task_id=task_id,
                source="agy",
                status="running",
                kind=str(norm.get("kind") or "step"),
                step=norm.get("step"),
                message=str(norm.get("message") or ""),
                details=norm.get("details") if isinstance(norm.get("details"), dict) else {},
                usage=norm.get("usage"),
                duration_seconds=norm.get("duration_seconds"),
            )

    _flush_text_buffer()
    if proc.stdout is not None:
        proc.stdout.close()
    returncode = proc.wait()
    stderr_thread.join(timeout=5.0)
    if proc.stderr is not None:
        proc.stderr.close()

    with stderr_lock:
        err_preview = "\n".join(stderr_tail[-8:])

    if returncode != 0:
        details: Dict[str, Any] = {"exit_code": returncode}
        if err_preview:
            details["stderr_preview"] = err_preview
        if final_result_event and isinstance(final_result_event.get("details"), dict):
            details["result"] = final_result_event["details"]
        run_obj, _ = store.record_event(
            run_id=run_id,
            task_id=task_id,
            source="agy",
            status="failed",
            kind="result",
            step="Finalize result",
            message=f"✗ agy exited with code {returncode}",
            details=details,
            usage=final_result_event.get("usage") if final_result_event else None,
            duration_seconds=final_result_event.get("duration_seconds") if final_result_event else None,
        )
        return returncode, run_obj

    if final_result_event is not None:
        res_details = dict(final_result_event.get("details") or {})
        res_details["exit_code"] = 0
        if err_preview and final_result_event.get("status") == "failed":
            res_details["stderr_preview"] = err_preview
        run_obj, _ = store.record_event(
            run_id=run_id,
            task_id=task_id,
            source="agy",
            status=str(final_result_event.get("status") or "passed"),
            kind="result",
            step=final_result_event.get("step") or "Finalize result",
            message=str(final_result_event.get("message") or "✓ agy completed"),
            details=res_details,
            usage=final_result_event.get("usage"),
            duration_seconds=final_result_event.get("duration_seconds"),
        )
        return (1 if final_result_event.get("status") == "failed" else 0), run_obj

    run_obj, _ = store.record_event(
        run_id=run_id,
        task_id=task_id,
        source="agy",
        status="passed",
        kind="result",
        step="Finalize result",
        message="✓ agy exited with code 0",
        details={"exit_code": 0},
    )
    return 0, run_obj
