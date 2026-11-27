"""Deterministic adaptive worker-profile routing policy for orchestrator tasks."""

from __future__ import annotations

import re
from dataclasses import asdict, dataclass
from typing import Any, Dict, List, Mapping, Optional, Sequence, Tuple, Union

from .redaction import redact_text

WORKBUDDY_PROFILE = "workbuddy_flash"
GEMINI_HIGH_PROFILE = "gemini4_high"
# Explicit escalation profile; never auto-selected by deterministic routing.
GEMINI_XHIGH_PROFILE = "gemini4_xhigh"

WORKBUDDY_MIN_FILES = 1
WORKBUDDY_MAX_FILES = 2
WORKBUDDY_MIN_NET_LINES = 0
WORKBUDDY_MAX_NET_LINES = 150
WORKBUDDY_MAX_WRITE_SCOPE_COUNT = 2
WORKBUDDY_ELIGIBLE_CHANGE_KINDS = frozenset({"docs", "ui", "test", "refactor"})

MAX_RISK_FLAG_LEN = 64
MAX_RISK_FLAGS_COUNT = 32
MAX_ROUTE_REASON_LEN = 240

SENSITIVE_RISK_FLAGS = frozenset(
    {
        "security",
        "credential",
        "credentials",
        "auth",
        "authentication",
        "authorization",
        "keychain",
        "cookie",
        "cookies",
        "token",
        "tokens",
        "secret",
        "secrets",
        "concurrency",
        "state_machine",
        "migration",
        "protocol",
        "shared_contract",
        "cross_module",
        "multi_module",
        "cross_platform",
        "platform_parity",
        "persistence",
        "database",
        "db",
        "network",
        "networking",
        "network_boundary",
        "api",
        "api_client",
        "http",
        "sse",
        "external_skill",
        "instruction_change",
        "command_construction",
        "cli_contract",
        "policy",
        "fallback",
        "retry",
        "critical",
        "high_risk",
    }
)

SENSITIVE_RISK_FLAG_TOKENS = frozenset(
    {
        "security",
        "credential",
        "credentials",
        "auth",
        "authentication",
        "authorization",
        "keychain",
        "cookie",
        "cookies",
        "token",
        "tokens",
        "secret",
        "secrets",
        "concurrency",
        "migration",
        "protocol",
        "persistence",
        "database",
        "network",
        "networking",
        "api",
        "http",
        "sse",
        "policy",
        "fallback",
        "retry",
        "critical",
        "sensitive",
        "privacy",
        "encryption",
        "crypto",
        "rbac",
        "jwt",
        "password",
        "passwd",
    }
)


@dataclass(frozen=True)
class RoutingSignals:
    """Documented input signals evaluated by the deterministic worker router.

    Attributes:
        expected_files: Estimated number of modified files (WorkBuddy requires 1..2).
        expected_net_lines: Estimated net changed lines (WorkBuddy requires 0..150).
        deterministic_gate: Whether deterministic verification gates exist (must be True).
        change_kind: Normalized change classification (WorkBuddy allowlist:
            docs, ui, test, refactor).
        risk_flags: Operational or risk labels attached to the task.
        cross_module: Whether the change crosses module boundaries (must be False).
        write_scope_count: Number of declared write_scope entries (must be <= 2).
    """

    expected_files: Optional[int] = None
    expected_net_lines: Optional[int] = None
    deterministic_gate: Optional[bool] = None
    change_kind: Optional[str] = None
    risk_flags: Sequence[str] = ()
    cross_module: Optional[bool] = False
    write_scope_count: Optional[int] = 0

    def to_dict(self) -> Dict[str, Any]:
        """Serialize signals as a JSON-compatible dictionary."""
        data = asdict(self)
        data["risk_flags"] = list(self.risk_flags)
        return data


@dataclass(frozen=True)
class RoutingDecision:
    """Compact deterministic worker-routing decision."""

    worker_profile: str
    fallback_profile: Optional[str]
    route_reason: str
    risk_flags: Tuple[str, ...] = ()

    def to_dict(self) -> Dict[str, Any]:
        """Serialize the decision as a compact JSON-compatible dictionary."""
        return {
            "worker_profile": self.worker_profile,
            "fallback_profile": self.fallback_profile,
            "route_reason": self.route_reason,
            "risk_flags": list(self.risk_flags),
        }


def _is_strict_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _normalize_flag_name(flag: str) -> str:
    return re.sub(r"[^a-z0-9]+", "_", flag.strip().lower()).strip("_")


def is_sensitive_risk_flag(flag: str) -> bool:
    """Return True if a risk flag matches a sensitive or high-risk category."""
    norm = _normalize_flag_name(flag)
    if not norm:
        return False
    if norm in SENSITIVE_RISK_FLAGS:
        return True
    parts = set(norm.split("_"))
    return bool(parts & SENSITIVE_RISK_FLAG_TOKENS)


def _gemini_decision(
    reason: str,
    risk_flags: Tuple[str, ...] = (),
) -> RoutingDecision:
    safe_reason = redact_text(reason.strip(), max_len=MAX_ROUTE_REASON_LEN)
    if not safe_reason:
        safe_reason = "Defaulted to gemini4_high under conservative routing policy."
    return RoutingDecision(
        worker_profile=GEMINI_HIGH_PROFILE,
        fallback_profile=None,
        route_reason=safe_reason,
        risk_flags=risk_flags,
    )


def _extract_risk_flags(raw_flags: Any) -> Tuple[Optional[Tuple[str, ...]], Optional[str]]:
    if raw_flags is None:
        return (), None
    if not isinstance(raw_flags, (list, tuple)):
        return None, "Invalid risk_flags signal (expected list); defaulted to gemini4_high."
    if len(raw_flags) > MAX_RISK_FLAGS_COUNT:
        return None, f"risk_flags exceeds max count ({MAX_RISK_FLAGS_COUNT}); defaulted to gemini4_high."
    cleaned: List[str] = []
    for item in raw_flags:
        if not isinstance(item, str):
            return None, "Invalid non-string risk_flags entry; defaulted to gemini4_high."
        stripped = item.strip()
        if not stripped:
            return None, "Invalid empty risk_flags entry; defaulted to gemini4_high."
        if len(stripped) > MAX_RISK_FLAG_LEN:
            return None, f"risk_flags entry exceeds {MAX_RISK_FLAG_LEN} chars; defaulted to gemini4_high."
        cleaned.append(redact_text(stripped, max_len=MAX_RISK_FLAG_LEN))
    return tuple(cleaned), None


def route_worker(
    signals: Optional[Union[RoutingSignals, Mapping[str, Any]]],
) -> RoutingDecision:
    """Deterministically route a task to workbuddy_flash or gemini4_high.

    WorkBuddy (workbuddy_flash) is strictly allowlist-only. Any missing,
    invalid, sensitive, cross-module, oversized, or uncertain signal defaults
    to gemini4_high. gemini4_xhigh is never auto-selected.
    """
    if isinstance(signals, RoutingSignals):
        signal_map: Mapping[str, Any] = signals.to_dict()
    elif isinstance(signals, Mapping):
        signal_map = signals
    else:
        return _gemini_decision("Missing or invalid routing signals; defaulted to gemini4_high.")

    flags, flags_err = _extract_risk_flags(signal_map.get("risk_flags"))
    if flags_err is not None or flags is None:
        return _gemini_decision(flags_err or "Invalid risk_flags signal; defaulted to gemini4_high.")

    sensitive_matched = [flag for flag in flags if is_sensitive_risk_flag(flag)]
    if sensitive_matched:
        preview = ", ".join(redact_text(f, max_len=32) for f in sensitive_matched[:3])
        if len(sensitive_matched) > 3:
            preview += f" (+{len(sensitive_matched) - 3} more)"
        return _gemini_decision(
            f"Sensitive risk flag ({preview}) forces gemini4_high.",
            risk_flags=flags,
        )

    if "cross_module" in signal_map:
        cross_module = signal_map.get("cross_module")
        if not isinstance(cross_module, bool):
            return _gemini_decision(
                "Invalid cross_module signal; defaulted to gemini4_high.",
                risk_flags=flags,
            )
        if cross_module:
            return _gemini_decision(
                "cross_module=true forces gemini4_high.",
                risk_flags=flags,
            )

    if "write_scope_count" in signal_map:
        write_scope_count = signal_map.get("write_scope_count")
        if not _is_strict_int(write_scope_count) or write_scope_count < 0:
            return _gemini_decision(
                "Invalid write_scope_count signal; defaulted to gemini4_high.",
                risk_flags=flags,
            )
        if write_scope_count > WORKBUDDY_MAX_WRITE_SCOPE_COUNT:
            return _gemini_decision(
                f"write_scope_count={write_scope_count} exceeds WorkBuddy limit (<={WORKBUDDY_MAX_WRITE_SCOPE_COUNT}); routed to gemini4_high.",
                risk_flags=flags,
            )

    if "expected_files" not in signal_map or signal_map.get("expected_files") is None:
        return _gemini_decision(
            "Missing expected_files signal; defaulted to gemini4_high.",
            risk_flags=flags,
        )
    expected_files = signal_map.get("expected_files")
    if not _is_strict_int(expected_files):
        return _gemini_decision(
            "Invalid expected_files signal; defaulted to gemini4_high.",
            risk_flags=flags,
        )
    if expected_files < WORKBUDDY_MIN_FILES or expected_files > WORKBUDDY_MAX_FILES:
        return _gemini_decision(
            f"expected_files={expected_files} outside WorkBuddy allowlist ({WORKBUDDY_MIN_FILES}..{WORKBUDDY_MAX_FILES}); routed to gemini4_high.",
            risk_flags=flags,
        )

    if "expected_net_lines" not in signal_map or signal_map.get("expected_net_lines") is None:
        return _gemini_decision(
            "Missing expected_net_lines signal; defaulted to gemini4_high.",
            risk_flags=flags,
        )
    expected_net_lines = signal_map.get("expected_net_lines")
    if not _is_strict_int(expected_net_lines):
        return _gemini_decision(
            "Invalid expected_net_lines signal; defaulted to gemini4_high.",
            risk_flags=flags,
        )
    if expected_net_lines < WORKBUDDY_MIN_NET_LINES or expected_net_lines > WORKBUDDY_MAX_NET_LINES:
        return _gemini_decision(
            f"expected_net_lines={expected_net_lines} outside WorkBuddy allowlist ({WORKBUDDY_MIN_NET_LINES}..{WORKBUDDY_MAX_NET_LINES}); routed to gemini4_high.",
            risk_flags=flags,
        )

    if "deterministic_gate" not in signal_map or signal_map.get("deterministic_gate") is None:
        return _gemini_decision(
            "Missing deterministic_gate signal; defaulted to gemini4_high.",
            risk_flags=flags,
        )
    deterministic_gate = signal_map.get("deterministic_gate")
    if not isinstance(deterministic_gate, bool):
        return _gemini_decision(
            "Invalid deterministic_gate signal; defaulted to gemini4_high.",
            risk_flags=flags,
        )
    if not deterministic_gate:
        return _gemini_decision(
            "deterministic_gate=false forces gemini4_high.",
            risk_flags=flags,
        )

    if "change_kind" not in signal_map or signal_map.get("change_kind") is None:
        return _gemini_decision(
            "Missing change_kind signal; defaulted to gemini4_high.",
            risk_flags=flags,
        )
    raw_kind = signal_map.get("change_kind")
    if not isinstance(raw_kind, str) or not raw_kind.strip():
        return _gemini_decision(
            "Invalid change_kind signal; defaulted to gemini4_high.",
            risk_flags=flags,
        )
    change_kind = raw_kind.strip().lower()
    if change_kind not in WORKBUDDY_ELIGIBLE_CHANGE_KINDS:
        safe_kind = redact_text(change_kind, max_len=32)
        return _gemini_decision(
            f"change_kind '{safe_kind}' is outside WorkBuddy allowlist; routed to gemini4_high.",
            risk_flags=flags,
        )

    reason = redact_text(
        (
            f"Eligible for workbuddy_flash: {change_kind} change "
            f"({expected_files} file(s), {expected_net_lines} net line(s), deterministic gate)."
        ),
        max_len=MAX_ROUTE_REASON_LEN,
    )
    return RoutingDecision(
        worker_profile=WORKBUDDY_PROFILE,
        fallback_profile=GEMINI_HIGH_PROFILE,
        route_reason=reason,
        risk_flags=flags,
    )
