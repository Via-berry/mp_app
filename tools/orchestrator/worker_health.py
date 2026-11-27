"""Bounded HTTP health preflight checks for WorkBuddy worker bridges."""

from __future__ import annotations

import http.client
import json
import math
import os
import socket
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from typing import Any, Callable, Dict, Optional, Union

from .redaction import REDACTED, redact_text
from .state import VALID_WORKER_PROFILES, ValidationError

WORKBUDDY_PROFILE = "workbuddy_flash"
WORKBUDDY_HEALTH_URL_ENV = "MOVIEPILOT_WORKBUDDY_HEALTH_URL"
WORKBUDDY_HEALTH_TIMEOUT_ENV = "MOVIEPILOT_WORKBUDDY_HEALTH_TIMEOUT"
DEFAULT_WORKBUDDY_HEALTH_URL = "http://192.168.50.81:8799/health"
DEFAULT_WORKBUDDY_HEALTH_TIMEOUT = 3.0
MIN_HEALTH_TIMEOUT_SECONDS = 0.5
MAX_HEALTH_TIMEOUT_SECONDS = 30.0
MAX_HEALTH_RESPONSE_BYTES = 65536


@dataclass(frozen=True)
class WorkerHealthResult:
    """Pure, redacted result model for a worker bridge health preflight check."""

    worker_profile: str
    ok: bool
    category: str
    message: str
    status_code: Optional[int] = None
    model: Optional[str] = None
    allowlist_count: Optional[int] = None
    url: Optional[str] = None
    timeout_seconds: Optional[float] = None
    duration_seconds: Optional[float] = None

    def to_dict(self) -> Dict[str, Any]:
        """Serialize health check metadata to a compact JSON-compatible dictionary."""
        data: Dict[str, Any] = {
            "worker_profile": self.worker_profile,
            "ok": bool(self.ok),
            "category": self.category,
            "message": self.message,
        }
        if self.status_code is not None:
            data["status_code"] = self.status_code
        if self.model is not None:
            data["model"] = self.model
        if self.allowlist_count is not None:
            data["allowlist_count"] = self.allowlist_count
        if self.url is not None:
            data["url"] = self.url
        if self.timeout_seconds is not None:
            data["timeout_seconds"] = self.timeout_seconds
        if self.duration_seconds is not None:
            data["duration_seconds"] = self.duration_seconds
        return data

    def to_json(self) -> str:
        """Render the health check result as a compact single-line JSON string."""
        return json.dumps(self.to_dict(), separators=(",", ":"), ensure_ascii=False)


def validate_health_url(raw_url: str) -> str:
    """Validate that a health endpoint URL is safe HTTP/HTTPS without userinfo or fragments."""
    if not isinstance(raw_url, str):
        raise ValidationError("Health check URL must be a string.")
    cleaned = raw_url.strip()
    if not cleaned:
        raise ValidationError("Health check URL must not be empty.")
    if any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in cleaned):
        raise ValidationError("Health check URL must not contain whitespace or control characters.")
    if "#" in cleaned:
        raise ValidationError("Health check URL must not contain a fragment.")

    parsed = urllib.parse.urlsplit(cleaned)
    scheme = parsed.scheme.lower()
    if scheme not in ("http", "https"):
        raise ValidationError(
            f"Unsupported health check URL scheme '{parsed.scheme}'; only http and https are allowed."
        )
    if parsed.fragment:
        raise ValidationError("Health check URL must not contain a fragment.")
    if parsed.username is not None or parsed.password is not None or "@" in parsed.netloc:
        raise ValidationError("Health check URL must not contain embedded userinfo credentials.")
    if not parsed.hostname:
        raise ValidationError("Health check URL is missing a host.")
    try:
        _ = parsed.port
    except ValueError as exc:
        raise ValidationError(f"Health check URL has an invalid port: {exc}") from exc
    return cleaned


def resolve_health_url(url: Optional[str] = None) -> str:
    """Resolve and validate the WorkBuddy health URL from argument, env, or default."""
    if url is not None:
        raw = url
    else:
        env_url = os.environ.get(WORKBUDDY_HEALTH_URL_ENV, "").strip()
        raw = env_url if env_url else DEFAULT_WORKBUDDY_HEALTH_URL
    return validate_health_url(raw)


def resolve_health_timeout(timeout: Optional[Union[float, int, str]] = None) -> float:
    """Resolve, validate, and clamp the WorkBuddy health timeout to 0.5..30 seconds."""
    if timeout is None:
        env_timeout = os.environ.get(WORKBUDDY_HEALTH_TIMEOUT_ENV, "").strip()
        if not env_timeout:
            return DEFAULT_WORKBUDDY_HEALTH_TIMEOUT
        raw: Union[float, int, str] = env_timeout
    else:
        raw = timeout

    if isinstance(raw, bool):
        raise ValidationError("Health check timeout must be a positive number, not a boolean.")
    if isinstance(raw, str):
        raw = raw.strip()
        if not raw:
            raise ValidationError("Health check timeout must not be empty.")
    try:
        val = float(raw)
    except (TypeError, ValueError) as exc:
        raise ValidationError(f"Invalid health check timeout '{raw}': expected a number.") from exc

    if not math.isfinite(val) or val <= 0:
        raise ValidationError(
            f"Invalid health check timeout '{raw}': must be a finite positive number."
        )

    clamped = max(MIN_HEALTH_TIMEOUT_SECONDS, min(MAX_HEALTH_TIMEOUT_SECONDS, val))
    return round(clamped, 3)


def _extract_safe_model(payload: Dict[str, Any]) -> Optional[str]:
    raw_model = payload.get("model")
    if not isinstance(raw_model, str):
        return None
    stripped = raw_model.strip()
    if not stripped:
        return None
    cleaned = redact_text(stripped, max_len=120)
    if not cleaned or cleaned == REDACTED:
        return None
    return cleaned


def _extract_allowlist_count(payload: Dict[str, Any]) -> Optional[int]:
    if "allowlist_count" in payload:
        count_val = payload.get("allowlist_count")
        if isinstance(count_val, int) and not isinstance(count_val, bool) and count_val >= 0:
            return count_val
    if "allowlist" in payload:
        allowlist_val = payload.get("allowlist")
        if isinstance(allowlist_val, list):
            return len(allowlist_val)
        if isinstance(allowlist_val, int) and not isinstance(allowlist_val, bool) and allowlist_val >= 0:
            return allowlist_val
    return None


def _is_timeout_error(reason: Any) -> bool:
    if isinstance(reason, (TimeoutError, socket.timeout)):
        return True
    return "timed out" in str(reason).lower()


def check_workbuddy_health(
    *,
    url: Optional[str] = None,
    timeout: Optional[Union[float, int, str]] = None,
    opener: Optional[Callable[..., Any]] = None,
) -> WorkerHealthResult:
    """Perform a bounded HTTP GET health check against the WorkBuddy bridge."""
    resolved_url = resolve_health_url(url)
    resolved_timeout = resolve_health_timeout(timeout)
    safe_url = redact_text(resolved_url, max_len=240)
    http_open = opener if opener is not None else urllib.request.urlopen

    req = urllib.request.Request(
        resolved_url,
        method="GET",
        headers={"Accept": "application/json"},
    )
    started = time.monotonic()

    try:
        with http_open(req, timeout=resolved_timeout) as resp:
            elapsed = round(time.monotonic() - started, 3)
            raw_status = getattr(resp, "status", None)
            if raw_status is None and hasattr(resp, "getcode"):
                raw_status = resp.getcode()
            status_code = int(raw_status) if isinstance(raw_status, int) else None

            if status_code is None or not (200 <= status_code < 300):
                return WorkerHealthResult(
                    worker_profile=WORKBUDDY_PROFILE,
                    ok=False,
                    category="http_error",
                    message=f"WorkBuddy health endpoint returned HTTP {status_code}",
                    status_code=status_code,
                    url=safe_url,
                    timeout_seconds=resolved_timeout,
                    duration_seconds=elapsed,
                )

            raw_bytes = resp.read(MAX_HEALTH_RESPONSE_BYTES + 1)
    except urllib.error.HTTPError as exc:
        elapsed = round(time.monotonic() - started, 3)
        code = getattr(exc, "code", None)
        if hasattr(exc, "close"):
            try:
                exc.close()
            except Exception:
                pass
        return WorkerHealthResult(
            worker_profile=WORKBUDDY_PROFILE,
            ok=False,
            category="http_error",
            message=f"WorkBuddy health endpoint returned HTTP {code}",
            status_code=int(code) if isinstance(code, int) else None,
            url=safe_url,
            timeout_seconds=resolved_timeout,
            duration_seconds=elapsed,
        )
    except (TimeoutError, socket.timeout):
        elapsed = round(time.monotonic() - started, 3)
        return WorkerHealthResult(
            worker_profile=WORKBUDDY_PROFILE,
            ok=False,
            category="timeout",
            message=f"WorkBuddy health check timed out after {resolved_timeout:.1f}s",
            url=safe_url,
            timeout_seconds=resolved_timeout,
            duration_seconds=elapsed,
        )
    except urllib.error.URLError as exc:
        elapsed = round(time.monotonic() - started, 3)
        if _is_timeout_error(exc.reason):
            return WorkerHealthResult(
                worker_profile=WORKBUDDY_PROFILE,
                ok=False,
                category="timeout",
                message=f"WorkBuddy health check timed out after {resolved_timeout:.1f}s",
                url=safe_url,
                timeout_seconds=resolved_timeout,
                duration_seconds=elapsed,
            )
        reason_text = redact_text(str(exc.reason or type(exc).__name__), max_len=160)
        return WorkerHealthResult(
            worker_profile=WORKBUDDY_PROFILE,
            ok=False,
            category="network_error",
            message=f"WorkBuddy health check network error: {reason_text}",
            url=safe_url,
            timeout_seconds=resolved_timeout,
            duration_seconds=elapsed,
        )
    except (http.client.HTTPException, OSError) as exc:
        elapsed = round(time.monotonic() - started, 3)
        return WorkerHealthResult(
            worker_profile=WORKBUDDY_PROFILE,
            ok=False,
            category="network_error",
            message=f"WorkBuddy health check transport error ({type(exc).__name__})",
            url=safe_url,
            timeout_seconds=resolved_timeout,
            duration_seconds=elapsed,
        )

    if not isinstance(raw_bytes, (bytes, bytearray)):
        return WorkerHealthResult(
            worker_profile=WORKBUDDY_PROFILE,
            ok=False,
            category="malformed_json",
            message="WorkBuddy health endpoint returned non-bytes response",
            status_code=status_code,
            url=safe_url,
            timeout_seconds=resolved_timeout,
            duration_seconds=elapsed,
        )

    if len(raw_bytes) > MAX_HEALTH_RESPONSE_BYTES:
        return WorkerHealthResult(
            worker_profile=WORKBUDDY_PROFILE,
            ok=False,
            category="malformed_json",
            message=f"WorkBuddy health response exceeded {MAX_HEALTH_RESPONSE_BYTES} bytes",
            status_code=status_code,
            url=safe_url,
            timeout_seconds=resolved_timeout,
            duration_seconds=elapsed,
        )

    try:
        decoded = raw_bytes.decode("utf-8")
        payload = json.loads(decoded)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return WorkerHealthResult(
            worker_profile=WORKBUDDY_PROFILE,
            ok=False,
            category="malformed_json",
            message="WorkBuddy health endpoint returned malformed JSON",
            status_code=status_code,
            url=safe_url,
            timeout_seconds=resolved_timeout,
            duration_seconds=elapsed,
        )

    if not isinstance(payload, dict):
        return WorkerHealthResult(
            worker_profile=WORKBUDDY_PROFILE,
            ok=False,
            category="malformed_json",
            message="WorkBuddy health response JSON must be an object",
            status_code=status_code,
            url=safe_url,
            timeout_seconds=resolved_timeout,
            duration_seconds=elapsed,
        )

    safe_model = _extract_safe_model(payload)
    allowlist_count = _extract_allowlist_count(payload)
    if payload.get("ok") is not True:
        return WorkerHealthResult(
            worker_profile=WORKBUDDY_PROFILE,
            ok=False,
            category="unhealthy_status",
            message="WorkBuddy health endpoint did not report ok=true",
            status_code=status_code,
            model=safe_model,
            allowlist_count=allowlist_count,
            url=safe_url,
            timeout_seconds=resolved_timeout,
            duration_seconds=elapsed,
        )

    return WorkerHealthResult(
        worker_profile=WORKBUDDY_PROFILE,
        ok=True,
        category="ok",
        message="WorkBuddy bridge healthy",
        status_code=status_code,
        model=safe_model,
        allowlist_count=allowlist_count,
        url=safe_url,
        timeout_seconds=resolved_timeout,
        duration_seconds=elapsed,
    )


def check_worker_health(
    worker_profile: str = WORKBUDDY_PROFILE,
    *,
    url: Optional[str] = None,
    timeout: Optional[Union[float, int, str]] = None,
    opener: Optional[Callable[..., Any]] = None,
) -> WorkerHealthResult:
    """Run a read-only health check for a supported worker profile."""
    if not isinstance(worker_profile, str) or worker_profile not in VALID_WORKER_PROFILES:
        raise ValidationError(
            f"Invalid worker_profile '{worker_profile}'. Expected one of: {', '.join(VALID_WORKER_PROFILES)}"
        )
    if worker_profile != WORKBUDDY_PROFILE:
        raise ValidationError(
            f"Health check is only supported for worker_profile '{WORKBUDDY_PROFILE}', got '{worker_profile}'."
        )
    return check_workbuddy_health(url=url, timeout=timeout, opener=opener)
