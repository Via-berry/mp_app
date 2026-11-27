"""Subprocess runner and stream-json event normalizer for Antigravity CLI (agy)."""

from __future__ import annotations

import json
import os
import subprocess
import threading
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

from . import worker_health
from .redaction import REDACTED, _TOKEN_COUNT_ALLOWLIST, _normalize_key, redact_text, redact_value
from .state import (
    DEFAULT_WORKER_PROFILE,
    VALID_WORKER_PROFILES,
    WORKBUDDY_WORKER_PROFILE,
    StateStore,
    ValidationError,
)

DEFAULT_AGY_BIN = "/opt/homebrew/bin/agy"
DEFAULT_WORKBUDDY_BIN = "~/.local/bin/agy-ds"
DEFAULT_GEMINI_BIN = "~/.local/bin/agy-gemini"
DEFAULT_GEMINI_HIGH_MODEL = "gemini-4-hydrogen-high"
DEFAULT_GEMINI_XHIGH_MODEL = "gemini-4-hydrogen-xhigh"
WORKBUDDY_EXPECTED_MODEL = "wb-deepseek-v4.1-flash"

WORKER_PROFILE_SPECS: Dict[str, Dict[str, Any]] = {
    "legacy": {
        "backend": "agy",
        "binary_env": "MOVIEPILOT_AGY",
        "default_binary": DEFAULT_AGY_BIN,
        "model_env": None,
        "default_model": None,
        "pass_model_flag": False,
        "default_effort": "medium",
    },
    "workbuddy_flash": {
        "backend": "workbuddy",
        "binary_env": "MOVIEPILOT_AGY_WORKBUDDY",
        "default_binary": DEFAULT_WORKBUDDY_BIN,
        "model_env": None,
        "default_model": WORKBUDDY_EXPECTED_MODEL,
        "pass_model_flag": False,
        "default_effort": None,
    },
    "gemini4_high": {
        "backend": "gemini",
        "binary_env": "MOVIEPILOT_AGY_GEMINI",
        "default_binary": DEFAULT_GEMINI_BIN,
        "model_env": "MOVIEPILOT_GEMINI_HIGH_MODEL",
        "default_model": DEFAULT_GEMINI_HIGH_MODEL,
        "pass_model_flag": True,
        "default_effort": "high",
    },
    "gemini4_xhigh": {
        "backend": "gemini",
        "binary_env": "MOVIEPILOT_AGY_GEMINI",
        "default_binary": DEFAULT_GEMINI_BIN,
        "model_env": "MOVIEPILOT_GEMINI_XHIGH_MODEL",
        "default_model": DEFAULT_GEMINI_XHIGH_MODEL,
        "pass_model_flag": True,
        "default_effort": "xhigh",
    },
}

VALID_MODES = ("accept-edits", "auto", "plan")
VALID_EFFORTS = ("low", "medium", "high", "xhigh", "max")

_REASONING_KEYWORDS = ("think", "thought", "reason", "analysis")
_REASONING_KEY_SUBSTRINGS = ("thinking", "thought", "reasoning", "analysis")
_REASONING_TEXT_KEYS = frozenset(
    {
        "thinking",
        "thought",
        "thoughts",
        "reasoning",
        "reasoning_content",
        "reasoning_text",
        "thinking_text",
        "thought_text",
        "analysis",
        "analysis_text",
        "analysis_delta",
        "internal_analysis",
        "chain_of_thought",
        "cot",
        "internal_reasoning",
    }
)
_SAFE_OPERATIONAL_KEYS_IN_REASONING = frozenset(
    {
        "event",
        "type",
        "event_type",
        "step_type",
        "step_index",
        "state",
        "status",
        "result_status",
        "tool_name",
        "name",
        "id",
        "event_id",
        "seq",
        "timestamp",
        "run_id",
        "task_id",
        "source",
        "kind",
        "conversation_id",
        "session_id",
        "model",
        "mode",
        "workspace",
        "duration_seconds",
        "duration",
        "elapsed_seconds",
        "path",
        "target",
        "command",
        "pattern",
        "line_length",
        "exit_code",
        "role",
        "index",
        "finish_reason",
        "usage",
    }
) | _TOKEN_COUNT_ALLOWLIST
_EXCLUDED_CONTENT_KEYS = frozenset(
    {
        "content",
        "text",
        "text_delta",
        "delta",
        "thinking",
        "thought",
        "thoughts",
        "reasoning",
        "reasoning_content",
        "reasoning_text",
        "thinking_text",
        "thought_text",
        "analysis",
        "chain_of_thought",
        "cot",
        "internal_reasoning",
    }
)
_UNKNOWN_EVENT_SCALAR_ALLOWLIST = (
    "conversation_id",
    "session_id",
    "step_index",
    "step_type",
    "tool_name",
    "state",
    "status",
    "result_status",
)
_ACTIVE_STATES = frozenset({"ACTIVE", "RUNNING", "IN_PROGRESS", "STARTED", "PENDING"})
_DONE_STATES = frozenset({"DONE", "COMPLETED", "SUCCESS", "SUCCEEDED", "FINISHED"})
_ERROR_STATES = frozenset({"FAILED", "ERROR", "FAILURE", "CANCELLED", "CANCELED", "TIMEOUT"})

_COMMAND_TOOLS = frozenset(
    {"run_command", "bash", "shell", "execute_command", "terminal", "exec_command"}
)
_FILE_PATH_TOOLS = frozenset(
    {
        "write_file",
        "edit_file",
        "read_file",
        "read",
        "view_file",
        "view",
        "sed",
        "find",
        "find_by_name",
        "grep",
        "grep_search",
        "list_dir",
        "replace_file_content",
        "multi_replace_file_content",
    }
)
_TOOL_OUTPUT_MAX_CHARS = 500


def resolve_agy_binary(worker_profile: str = DEFAULT_WORKER_PROFILE) -> str:
    """Return the worker binary path from profile env override or default path."""
    if worker_profile not in WORKER_PROFILE_SPECS:
        raise ValidationError(
            f"Invalid worker_profile '{worker_profile}'. Expected one of: {', '.join(VALID_WORKER_PROFILES)}"
        )
    spec = WORKER_PROFILE_SPECS[worker_profile]
    env_name = str(spec["binary_env"])
    default_bin = str(spec["default_binary"])
    override = os.environ.get(env_name, "").strip()
    raw_path = override if override else default_bin
    return os.path.expanduser(raw_path)


def resolve_worker_profile(
    worker_profile: str = DEFAULT_WORKER_PROFILE,
    *,
    agy_bin: Optional[str] = None,
    effort: Optional[str] = None,
    model: Optional[str] = None,
) -> Dict[str, Any]:
    """Resolve binary, backend, effort, and model settings for a validated worker profile."""
    if not isinstance(worker_profile, str) or worker_profile not in WORKER_PROFILE_SPECS:
        raise ValidationError(
            f"Invalid worker_profile '{worker_profile}'. Expected one of: {', '.join(VALID_WORKER_PROFILES)}"
        )
    spec = WORKER_PROFILE_SPECS[worker_profile]
    resolved_effort: Optional[str] = spec["default_effort"] if effort is None else effort
    if resolved_effort is not None and resolved_effort not in VALID_EFFORTS:
        raise ValidationError(
            f"Invalid agy effort '{resolved_effort}'. Expected one of: {', '.join(VALID_EFFORTS)}"
        )

    if agy_bin is not None and str(agy_bin).strip():
        binary = os.path.expanduser(str(agy_bin).strip())
    else:
        binary = resolve_agy_binary(worker_profile)

    cli_model: Optional[str] = None
    expected_model: Optional[str] = spec["default_model"]
    if spec["pass_model_flag"]:
        if model is not None and str(model).strip():
            resolved_model = str(model).strip()
        else:
            model_env = spec["model_env"]
            env_model = os.environ.get(model_env, "").strip() if model_env else ""
            resolved_model = env_model or str(spec["default_model"])
        cli_model = resolved_model
        expected_model = resolved_model

    return {
        "worker_profile": worker_profile,
        "backend": str(spec["backend"]),
        "binary": binary,
        "effort": resolved_effort,
        "cli_model": cli_model,
        "expected_model": expected_model,
    }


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
    effort: Optional[str] = None,
    schema_path: Optional[str] = None,
    allow_all_tools: bool = False,
    print_timeout: Optional[str] = "0",
    agy_bin: Optional[str] = None,
    conversation_id: Optional[str] = None,
    worker_profile: str = DEFAULT_WORKER_PROFILE,
    model: Optional[str] = None,
) -> List[str]:
    """Build the argv list for invoking agy in stream-json print mode."""
    if mode not in VALID_MODES:
        raise ValidationError(
            f"Invalid agy mode '{mode}'. Expected one of: {', '.join(VALID_MODES)}"
        )

    profile_cfg = resolve_worker_profile(
        worker_profile=worker_profile,
        agy_bin=agy_bin,
        effort=effort,
        model=model,
    )
    resolved_effort = profile_cfg["effort"]
    cli_model = profile_cfg["cli_model"]

    cmd: List[str] = [
        profile_cfg["binary"],
        "-p",
        prompt_text,
        "--mode",
        mode,
        "--output-format",
        "stream-json",
    ]
    if cli_model:
        cmd.extend(["--model", cli_model])
    if conversation_id is not None and str(conversation_id).strip():
        cmd.extend(["--conversation", str(conversation_id).strip()])
    if schema_path:
        cmd.extend(["--json-schema", str(schema_path)])
    if resolved_effort:
        cmd.extend(["--effort", resolved_effort])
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


def _is_reasoning_label(value: Any) -> bool:
    if value is None:
        return False
    lowered = str(value).strip().lower()
    return any(kw in lowered for kw in _REASONING_KEYWORDS)


def _extract_event_type(payload: Dict[str, Any]) -> str:
    raw_event = payload.get("event")
    event_val: Any = None
    if isinstance(raw_event, dict):
        event_val = raw_event.get("type") or raw_event.get("name") or raw_event.get("event")
    elif raw_event is not None:
        event_val = raw_event
    if not event_val:
        event_val = payload.get("type")
    return str(event_val or "unknown").strip().lower()


def _strip_excluded_fields(value: Any, excluded_keys: frozenset[str] = _EXCLUDED_CONTENT_KEYS) -> Any:
    """Recursively drop excluded content/reasoning fields at every depth."""
    if isinstance(value, dict):
        out: Dict[str, Any] = {}
        for raw_key, item in value.items():
            key_str = str(raw_key)
            norm = _normalize_key(key_str)
            if norm not in _TOKEN_COUNT_ALLOWLIST and (
                norm in excluded_keys or any(kw in norm for kw in _REASONING_KEY_SUBSTRINGS)
            ):
                continue
            out[key_str] = _strip_excluded_fields(item, excluded_keys=excluded_keys)
        return out
    if isinstance(value, list):
        return [_strip_excluded_fields(item, excluded_keys=excluded_keys) for item in value]
    return value


def _sanitize_usage(usage: Any) -> Optional[Dict[str, Any]]:
    if not isinstance(usage, dict):
        return None
    cleaned = _strip_excluded_fields(redact_value(usage))
    return cleaned if isinstance(cleaned, dict) else None


def _coerce_dict(value: Any) -> Dict[str, Any]:
    if isinstance(value, dict):
        return value
    if isinstance(value, str) and value.strip().startswith("{"):
        try:
            parsed = json.loads(value)
            if isinstance(parsed, dict):
                return parsed
        except json.JSONDecodeError:
            pass
    return {}


def _first_str(mapping: Dict[str, Any], keys: Tuple[str, ...], max_len: int = 200) -> Optional[str]:
    for key in keys:
        if key in mapping and mapping[key] is not None:
            val = str(mapping[key]).strip()
            if val:
                return redact_text(val, max_len=max_len)
    return None


def _extract_tool_output_preview(
    su: Dict[str, Any],
    tool_info: Dict[str, Any],
    payload: Dict[str, Any],
) -> Optional[str]:
    """Extract a redacted, bounded preview of tool output for completed/errored tool steps."""
    candidates = (
        tool_info.get("output"),
        tool_info.get("result"),
        tool_info.get("response"),
        tool_info.get("error"),
        tool_info.get("stdout"),
        tool_info.get("stderr"),
        su.get("tool_output"),
        su.get("output"),
        su.get("result"),
        su.get("response"),
        su.get("error"),
        su.get("text_delta"),
        payload.get("output"),
    )
    for cand in candidates:
        if cand is None:
            continue
        if isinstance(cand, (dict, list)):
            serialized = json.dumps(redact_value(cand, max_str_len=240), ensure_ascii=False)
            if serialized and serialized not in ("{}", "[]"):
                return redact_text(serialized, max_len=_TOOL_OUTPUT_MAX_CHARS)
        else:
            text = str(cand).strip()
            if text:
                return redact_text(text, max_len=_TOOL_OUTPUT_MAX_CHARS)
    return None


def _extract_tool_operational_info(
    tool_name: str,
    su: Dict[str, Any],
    tool_info: Dict[str, Any],
) -> Tuple[Dict[str, Any], str]:
    """Extract safe, redacted operational details and concise human suffix for a tool event."""
    raw_params = (
        tool_info.get("parameters")
        if "parameters" in tool_info
        else su.get("parameters")
    )
    if raw_params is None:
        raw_params = (
            tool_info.get("arguments")
            or su.get("arguments")
            or tool_info.get("args")
            or su.get("args")
            or tool_info.get("input")
            or su.get("input")
        )
    params = _coerce_dict(raw_params)
    t_lower = tool_name.strip().lower()
    extra_details: Dict[str, Any] = {}
    summary_suffix = ""

    if t_lower in _COMMAND_TOOLS:
        cmd_str = _first_str(
            params,
            ("CommandLine", "command_line", "command", "cmd", "script"),
            max_len=240,
        )
        if cmd_str:
            extra_details["command"] = cmd_str
            short_cmd = redact_text(cmd_str, max_len=90)
            summary_suffix = f": {short_cmd}"
        return extra_details, summary_suffix

    if t_lower in _FILE_PATH_TOOLS:
        path_val = _first_str(
            params,
            (
                "Path",
                "path",
                "TargetFile",
                "target_file",
                "file_path",
                "AbsolutePath",
                "DirectoryPath",
                "directory",
                "SearchPath",
                "SearchDirectory",
                "file",
            ),
            max_len=200,
        )
        pattern_val = _first_str(
            params,
            ("Pattern", "pattern", "Query", "query", "regex", "glob", "Includes"),
            max_len=140,
        )
        if path_val:
            extra_details["path"] = path_val
        if pattern_val:
            extra_details["pattern"] = pattern_val

        parts: List[str] = []
        if pattern_val:
            parts.append(f"pattern={redact_text(pattern_val, max_len=50)}")
        if path_val:
            parts.append(redact_text(path_val, max_len=80))
        if parts:
            summary_suffix = ": " + " ".join(parts)
        return extra_details, summary_suffix

    if t_lower == "update_steps":
        raw_steps = params.get("steps")
        if isinstance(raw_steps, list):
            sanitized_steps: List[Dict[str, str]] = []
            counts: Dict[str, int] = {}
            active_titles: List[str] = []
            for item in raw_steps[:24]:
                if not isinstance(item, dict):
                    continue
                title = redact_text(str(item.get("title") or "").strip(), max_len=120)
                st = str(item.get("status") or "pending").strip().lower()
                if not title:
                    continue
                sanitized_steps.append({"title": title, "status": st})
                counts[st] = counts.get(st, 0) + 1
                if st == "in_progress":
                    active_titles.append(title)
            if sanitized_steps:
                extra_details["steps"] = sanitized_steps
                extra_details["steps_summary"] = {
                    "total": len(sanitized_steps),
                    "counts": counts,
                }
                count_str = ", ".join(f"{k}={v}" for k, v in counts.items())
                if active_titles:
                    summary_suffix = f" ({count_str}; active: {redact_text(active_titles[0], max_len=60)})"
                else:
                    summary_suffix = f" ({count_str})"
        return extra_details, summary_suffix

    # Generic fallback: capture path or target if present, never full file contents.
    generic_path = _first_str(params, ("Path", "path", "TargetFile", "file_path", "url"), max_len=160)
    if generic_path:
        extra_details["target"] = generic_path
        summary_suffix = f": {redact_text(generic_path, max_len=80)}"
    return extra_details, summary_suffix


def _scrub_reasoning_obj(obj: Any, reasoning_context: bool = False) -> Any:
    """Recursively scrub hidden reasoning content, propagating reasoning context downward."""
    if isinstance(obj, dict):
        in_reasoning_ctx = (
            reasoning_context
            or _is_reasoning_label(_extract_event_type(obj))
            or _is_reasoning_label(obj.get("step_type"))
        )
        cleaned: Dict[str, Any] = {}
        for raw_key, val in obj.items():
            key_str = str(raw_key)
            norm = _normalize_key(key_str)
            is_reasoning_key = norm not in _TOKEN_COUNT_ALLOWLIST and (
                norm in _REASONING_TEXT_KEYS
                or any(kw in norm for kw in _REASONING_KEY_SUBSTRINGS)
            )
            if is_reasoning_key:
                if isinstance(val, (dict, list)):
                    cleaned[key_str] = _scrub_reasoning_obj(val, reasoning_context=True)
                else:
                    cleaned[key_str] = REDACTED
                continue
            if in_reasoning_ctx:
                if isinstance(val, (dict, list)):
                    cleaned[key_str] = _scrub_reasoning_obj(val, reasoning_context=True)
                elif isinstance(val, str) and norm not in _SAFE_OPERATIONAL_KEYS_IN_REASONING:
                    cleaned[key_str] = REDACTED
                else:
                    cleaned[key_str] = val
                continue
            cleaned[key_str] = _scrub_reasoning_obj(val, reasoning_context=False)
        return cleaned
    if isinstance(obj, list):
        out_list: List[Any] = []
        for item in obj:
            if isinstance(item, (dict, list)):
                out_list.append(_scrub_reasoning_obj(item, reasoning_context=reasoning_context))
            elif reasoning_context and isinstance(item, str):
                out_list.append(REDACTED)
            else:
                out_list.append(item)
        return out_list
    if reasoning_context and isinstance(obj, str):
        return REDACTED
    return obj


def sanitize_ndjson_line_for_log(raw_line: str) -> str:
    """Conservatively redact an agy NDJSON line before persisting it to disk.

    If the line is not valid JSON or cannot be safely redacted structurally,
    returns a redacted parse-error placeholder instead of the original line.
    """
    stripped = raw_line.strip()
    if not stripped:
        return ""
    try:
        parsed = json.loads(stripped)
        if not isinstance(parsed, (dict, list)):
            raise ValueError("Non-container JSON line")
        redacted_obj = redact_value(parsed)
        scrubbed_obj = _scrub_reasoning_obj(redacted_obj)
        return json.dumps(scrubbed_obj, ensure_ascii=False) + "\n"
    except Exception:
        placeholder = {
            "event": "log_parse_error",
            "message": "Unparseable NDJSON line omitted after redaction safety check",
            "line_length": len(stripped),
        }
        return json.dumps(placeholder, ensure_ascii=False) + "\n"


def sanitize_stderr_line_for_log(raw_line: str) -> str:
    """Conservatively redact a stderr line before persisting it to disk."""
    try:
        cleaned = redact_text(raw_line.rstrip("\r\n"))
        return cleaned + "\n"
    except Exception:
        return "[REDACTED STDERR LINE]\n"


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
                "line_length": len(stripped),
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
            "details": {"line_length": len(stripped)},
            "usage": None,
            "duration_seconds": None,
            "is_terminal_result": False,
            "coalesce_kind": None,
        }

    event_type = _extract_event_type(payload)

    if event_type == "init":
        init_obj = payload.get("init") if isinstance(payload.get("init"), dict) else {}
        details: Dict[str, Any] = {}
        for key in ("conversation_id", "session_id", "model", "mode", "workspace"):
            val = payload.get(key) if payload.get(key) is not None else init_obj.get(key)
            if val is not None:
                limit = 120 if key in ("conversation_id", "session_id") else 200
                cleaned = redact_value(val, max_str_len=limit)
                if isinstance(cleaned, str):
                    cleaned = cleaned.strip()
                if cleaned:
                    details[key] = cleaned
        model_label = details.get("model")
        conv_label = details.get("conversation_id")
        if model_label and conv_label:
            msg = f"▶ Session initialized (model: {model_label}, conversation: {conv_label})"
        elif model_label:
            msg = f"▶ Session initialized (model: {model_label})"
        elif conv_label:
            msg = f"▶ Session initialized (conversation: {conv_label})"
        else:
            msg = "▶ Session initialized"
        return {
            "kind": "milestone",
            "status": "running",
            "step": "Initialize agy session",
            "message": msg,
            "details": details,
            "conversation_id": conv_label if isinstance(conv_label, str) else None,
            "usage": None,
            "duration_seconds": None,
            "is_terminal_result": False,
            "coalesce_kind": None,
        }

    if event_type == "step_update":
        su = payload.get("step_update")
        if not isinstance(su, dict):
            su = payload
        tool_info = su.get("tool_info") if isinstance(su.get("tool_info"), dict) else {}

        raw_state = su.get("state") if su.get("state") is not None else payload.get("state")
        state = str(raw_state or "").strip().upper()
        raw_step_type = (
            su.get("step_type") if su.get("step_type") is not None else payload.get("step_type")
        )
        step_type = str(raw_step_type or "").strip()
        tool_name = (
            su.get("tool_name")
            if su.get("tool_name") is not None
            else (tool_info.get("tool_name") or tool_info.get("name") or payload.get("tool_name"))
        )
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
            op_details, op_suffix = _extract_tool_operational_info(clean_tool, su, tool_info)

            if state in _DONE_STATES:
                msg = f"✓ Completed tool: {clean_tool}{op_suffix}{dur_suffix}"
            elif state in _ERROR_STATES:
                msg = f"✗ Tool error: {clean_tool}{op_suffix}{dur_suffix}"
            elif state in _ACTIVE_STATES or not state:
                msg = f"▶ Running tool: {clean_tool}{op_suffix}"
            else:
                msg = f"• Tool {clean_tool}{op_suffix}: {state}"

            tool_details: Dict[str, Any] = {
                "tool_name": clean_tool,
                "state": state or "ACTIVE",
            }
            tool_details.update(op_details)
            if step_type:
                tool_details["step_type"] = redact_text(step_type, max_len=80)
            if duration is not None:
                tool_details["duration_seconds"] = duration
            if usage is not None:
                tool_details["usage"] = usage
            if state in _DONE_STATES or state in _ERROR_STATES:
                output_preview = _extract_tool_output_preview(su, tool_info, payload)
                if output_preview:
                    tool_details["output_preview"] = output_preview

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
                safe_response = _strip_excluded_fields(
                    redact_value(response, max_str_len=400),
                    excluded_keys=_REASONING_TEXT_KEYS,
                )
                res_details["response_preview"] = safe_response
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

    # Unknown structured event fallback: allowlist safe operational keys only.
    safe_details: Dict[str, Any] = {}
    if isinstance(payload.get("event"), str) and payload["event"].strip():
        safe_details["event"] = redact_text(payload["event"].strip(), max_len=80)
    elif event_type != "unknown":
        safe_details["event"] = redact_text(event_type, max_len=80)
    if isinstance(payload.get("type"), str) and payload["type"].strip():
        safe_details["type"] = redact_text(payload["type"].strip(), max_len=80)

    for key in _UNKNOWN_EVENT_SCALAR_ALLOWLIST:
        val = payload.get(key)
        if val is None or isinstance(val, (dict, list)):
            continue
        if isinstance(val, (int, float, bool)):
            safe_details[key] = val
        else:
            cleaned_scalar = redact_text(str(val).strip(), max_len=160)
            if cleaned_scalar:
                safe_details[key] = cleaned_scalar

    if "result_status" not in safe_details and isinstance(payload.get("result"), dict):
        res_st = payload["result"].get("status")
        if res_st is not None and not isinstance(res_st, (dict, list)):
            cleaned_res_st = redact_text(str(res_st).strip(), max_len=80)
            if cleaned_res_st:
                safe_details["result_status"] = cleaned_res_st

    duration = _safe_float(payload.get("duration_seconds"))
    if duration is not None:
        safe_details["duration_seconds"] = duration

    usage = _sanitize_usage(payload.get("usage"))
    if usage is not None:
        safe_details["usage"] = usage

    safe_details = _strip_excluded_fields(safe_details)
    if not isinstance(safe_details, dict):
        safe_details = {}

    conv_id = safe_details.get("conversation_id")
    return {
        "kind": "milestone",
        "status": "running",
        "step": f"Event: {redact_text(event_type, max_len=80)}",
        "message": f"• Stream event: {redact_text(event_type, max_len=80)}",
        "details": safe_details,
        "conversation_id": conv_id if isinstance(conv_id, str) else None,
        "usage": usage,
        "duration_seconds": duration,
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
    effort: Optional[str] = None,
    allow_all_tools: bool = False,
    print_timeout: str = "0",
    cwd: Optional[Path] = None,
    conversation_id: Optional[str] = None,
    worker_profile: Optional[str] = None,
    fallback_on_health_failure: bool = False,
    health_checker: Optional[Callable[[], worker_health.WorkerHealthResult]] = None,
) -> Tuple[int, Dict[str, Any]]:
    """Execute agy for a task, persist redacted NDJSON/stderr logs, and stream live normalized events.

    If conversation_id is provided, passes --conversation <id> to agy for rework and records it.
    """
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

    clean_conv_arg: Optional[str] = None
    if conversation_id is not None and str(conversation_id).strip():
        clean_conv_arg = redact_text(str(conversation_id).strip(), max_len=120)

    if mode not in VALID_MODES:
        raise ValidationError(
            f"Invalid agy mode '{mode}'. Expected one of: {', '.join(VALID_MODES)}"
        )
    if effort is not None and effort not in VALID_EFFORTS:
        raise ValidationError(
            f"Invalid agy effort '{effort}'. Expected one of: {', '.join(VALID_EFFORTS)}"
        )

    store.check_can_start_writer(run_id, task_id)
    resolved_profile = store.resolve_task_worker_profile(
        run_id=run_id,
        task_id=task_id,
        requested_profile=worker_profile,
        conversation_id=clean_conv_arg,
    )

    fallback_from: Optional[str] = None
    fallback_health_category: Optional[str] = None
    if resolved_profile == WORKBUDDY_WORKER_PROFILE:
        try:
            health_res = (
                health_checker()
                if health_checker is not None
                else worker_health.check_workbuddy_health()
            )
        except ValidationError as exc:
            health_res = worker_health.WorkerHealthResult(
                worker_profile=resolved_profile,
                ok=False,
                category="invalid_config",
                message=redact_text(str(exc), max_len=240),
            )

        if not health_res.ok:
            configured_fallback = store.get_task_fallback_profile(run_id, task_id)
            fail_reason: Optional[str] = None
            target_profile: Optional[str] = None

            if not fallback_on_health_failure:
                fail_reason = "health_preflight_failed"
            elif clean_conv_arg is not None:
                fail_reason = "conversation_resume_forbidden"
            elif configured_fallback is None:
                fail_reason = "no_fallback_profile"
            else:
                try:
                    target_profile = store.validate_health_fallback(
                        from_profile=resolved_profile,
                        to_profile=configured_fallback,
                        conversation_id=clean_conv_arg,
                    )
                except ValidationError:
                    fail_reason = "forbidden_fallback_target"

            if fail_reason is not None or target_profile is None:
                wb_cfg = resolve_worker_profile(worker_profile=resolved_profile, effort=effort)
                fail_details: Dict[str, Any] = {
                    "worker_profile": resolved_profile,
                    "backend": str(wb_cfg["backend"]),
                    "health_ok": False,
                    "health_category": health_res.category,
                    "health_message": redact_text(health_res.message, max_len=240),
                }
                if wb_cfg["expected_model"]:
                    fail_details["model"] = wb_cfg["expected_model"]
                if health_res.status_code is not None:
                    fail_details["health_status_code"] = health_res.status_code
                if fallback_on_health_failure and fail_reason:
                    fail_details["fallback_blocked_reason"] = fail_reason
                    if configured_fallback:
                        fail_details["configured_fallback_profile"] = configured_fallback
                if clean_conv_arg:
                    fail_details["conversation_id"] = clean_conv_arg

                fail_msg = (
                    f"✗ WorkBuddy health preflight failed ({health_res.category}): "
                    f"{redact_text(health_res.message, max_len=200)}"
                )
                if fallback_on_health_failure and fail_reason:
                    fail_msg += f" [fallback blocked: {fail_reason}]"

                run_obj, _ = store.record_event(
                    run_id=run_id,
                    task_id=task_id,
                    source="agy",
                    status="failed",
                    kind="error",
                    step="Health preflight",
                    message=fail_msg,
                    details=fail_details,
                    require_planned_agy=True,
                    worker_profile=resolved_profile,
                    backend=str(wb_cfg["backend"]),
                    model=wb_cfg["expected_model"],
                )
                return 1, run_obj

            target_cfg = resolve_worker_profile(worker_profile=target_profile, effort=effort)
            store.apply_health_fallback(
                run_id=run_id,
                task_id=task_id,
                from_profile=resolved_profile,
                to_profile=target_profile,
                health_category=health_res.category,
                health_message=health_res.message,
                backend=str(target_cfg["backend"]),
                model=target_cfg["expected_model"],
                health_status_code=health_res.status_code,
                conversation_id=clean_conv_arg,
            )
            fallback_from = resolved_profile
            fallback_health_category = health_res.category
            resolved_profile = target_profile

    profile_cfg = resolve_worker_profile(
        worker_profile=resolved_profile,
        effort=effort,
    )
    backend = str(profile_cfg["backend"])
    expected_model: Optional[str] = profile_cfg["expected_model"]
    resolved_effort: Optional[str] = profile_cfg["effort"]

    cmd = build_agy_command(
        prompt_text=prompt_text,
        mode=mode,
        effort=effort,
        schema_path=resolved_schema,
        allow_all_tools=allow_all_tools,
        print_timeout=print_timeout,
        agy_bin=profile_cfg["binary"],
        conversation_id=conversation_id,
        worker_profile=resolved_profile,
        model=profile_cfg["cli_model"],
    )

    redacted_ndjson_path, redacted_stderr_path = store.task_log_paths(run_id, task_id)
    launch_details: Dict[str, Any] = {
        "worker_profile": resolved_profile,
        "backend": backend,
        "mode": mode,
        "allow_all_tools": bool(allow_all_tools),
        "has_schema": resolved_schema is not None,
    }
    if resolved_effort:
        launch_details["effort"] = resolved_effort
    if expected_model:
        launch_details["model"] = expected_model
    if clean_conv_arg:
        launch_details["conversation_id"] = clean_conv_arg
    if fallback_from:
        launch_details["fallback_from"] = fallback_from
    if fallback_health_category:
        launch_details["health_category"] = fallback_health_category

    launch_meta_parts = [f"profile={resolved_profile}", f"backend={backend}"]
    if expected_model:
        launch_meta_parts.append(f"model={expected_model}")
    if fallback_from:
        launch_meta_parts.append(f"fallback_from={fallback_from}")
    launch_meta_parts.append(f"mode={mode}")
    if resolved_effort:
        launch_meta_parts.append(f"effort={resolved_effort}")
    if clean_conv_arg:
        launch_meta_parts.append(f"conversation={clean_conv_arg}")

    store.record_event(
        run_id=run_id,
        task_id=task_id,
        source="agy",
        status="running",
        kind="milestone",
        step="Launch agy",
        message=f"▶ Launching agy ({', '.join(launch_meta_parts)})",
        details=launch_details,
        conversation_id=clean_conv_arg,
        require_planned_agy=True,
        disallow_already_running_writer=True,
        worker_profile=resolved_profile,
        backend=backend,
        model=expected_model,
    )

    stderr_tail: List[str] = []
    stderr_lock = threading.Lock()
    proc: Optional[subprocess.Popen[str]] = None
    stderr_thread: Optional[threading.Thread] = None
    terminal_recorded = False

    def _terminate_and_reap(child: Optional[subprocess.Popen[str]]) -> None:
        if child is None:
            return
        try:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=3.0)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=3.0)
        except Exception:
            pass

    def _attach_profile_meta(target_details: Dict[str, Any]) -> Dict[str, Any]:
        target_details.setdefault("worker_profile", resolved_profile)
        target_details.setdefault("backend", backend)
        if expected_model:
            target_details.setdefault("model", expected_model)
        if fallback_from:
            target_details.setdefault("fallback_from", fallback_from)
        if fallback_health_category:
            target_details.setdefault("health_category", fallback_health_category)
        return target_details

    try:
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
                details=_attach_profile_meta(
                    {"binary": cmd[0], "error": redact_text(str(exc), max_len=240)}
                ),
            )
            terminal_recorded = True
            return 127, run_obj

        def _drain_stderr() -> None:
            assert proc is not None and proc.stderr is not None
            with open(redacted_stderr_path, "a", encoding="utf-8") as err_handle:
                for line in iter(proc.stderr.readline, ""):
                    sanitized_line = sanitize_stderr_line_for_log(line)
                    err_handle.write(sanitized_line)
                    err_handle.flush()
                    clean = redact_text(sanitized_line.rstrip("\r\n"), max_len=300)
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
        with open(redacted_ndjson_path, "a", encoding="utf-8") as sanitized_log_handle:
            for stream_line in iter(proc.stdout.readline, ""):
                sanitized_ndjson = sanitize_ndjson_line_for_log(stream_line)
                if sanitized_ndjson:
                    sanitized_log_handle.write(sanitized_ndjson)
                    sanitized_log_handle.flush()

                norm = normalize_agy_line(stream_line)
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

                evt_details = (
                    dict(norm.get("details") or {})
                    if isinstance(norm.get("details"), dict)
                    else {}
                )
                if norm.get("step") == "Initialize agy session":
                    _attach_profile_meta(evt_details)

                store.record_event(
                    run_id=run_id,
                    task_id=task_id,
                    source="agy",
                    status="running",
                    kind=str(norm.get("kind") or "step"),
                    step=norm.get("step"),
                    message=str(norm.get("message") or ""),
                    details=evt_details,
                    usage=norm.get("usage"),
                    duration_seconds=norm.get("duration_seconds"),
                    conversation_id=norm.get("conversation_id"),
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
            details: Dict[str, Any] = _attach_profile_meta({"exit_code": returncode})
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
            terminal_recorded = True
            return returncode, run_obj

        if final_result_event is not None:
            res_details = _attach_profile_meta(dict(final_result_event.get("details") or {}))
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
            terminal_recorded = True
            return (1 if final_result_event.get("status") == "failed" else 0), run_obj

        run_obj, _ = store.record_event(
            run_id=run_id,
            task_id=task_id,
            source="agy",
            status="passed",
            kind="result",
            step="Finalize result",
            message="✓ agy exited with code 0",
            details=_attach_profile_meta({"exit_code": 0}),
        )
        terminal_recorded = True
        return 0, run_obj
    except BaseException as exc:
        _terminate_and_reap(proc)
        if stderr_thread is not None and stderr_thread.is_alive():
            stderr_thread.join(timeout=2.0)
        if not terminal_recorded:
            is_interrupt = isinstance(exc, KeyboardInterrupt)
            with stderr_lock:
                err_preview = "\n".join(stderr_tail[-8:])
            fail_details: Dict[str, Any] = _attach_profile_meta(
                {
                    "interrupted": is_interrupt,
                    "error_type": type(exc).__name__,
                }
            )
            if not is_interrupt and str(exc):
                fail_details["error"] = redact_text(str(exc), max_len=240)
            if err_preview:
                fail_details["stderr_preview"] = err_preview
            fail_msg = (
                "✗ agy execution interrupted (KeyboardInterrupt)"
                if is_interrupt
                else f"✗ agy execution failed due to {type(exc).__name__}: {redact_text(str(exc), max_len=200)}"
            )
            try:
                store.record_event(
                    run_id=run_id,
                    task_id=task_id,
                    source="agy",
                    status="failed",
                    kind="error",
                    step="Interrupted" if is_interrupt else "Execution error",
                    message=fail_msg,
                    details=fail_details,
                )
                terminal_recorded = True
            except Exception:
                pass
        raise
    finally:
        _terminate_and_reap(proc)
        if proc is not None:
            for pipe in (proc.stdout, proc.stderr):
                if pipe is not None:
                    try:
                        pipe.close()
                    except Exception:
                        pass
        if stderr_thread is not None and stderr_thread.is_alive():
            stderr_thread.join(timeout=1.0)
