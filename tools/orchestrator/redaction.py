"""Conservative secret redaction utilities for logs, events, and previews."""

from __future__ import annotations

import re
from typing import Any, Dict, List, Pattern, Tuple

REDACTED = "[REDACTED]"

_TOKEN_COUNT_ALLOWLIST = frozenset(
    {
        "input_tokens",
        "output_tokens",
        "total_tokens",
        "cached_tokens",
        "cache_read_tokens",
        "cache_creation_tokens",
        "reasoning_tokens",
        "prompt_tokens",
        "completion_tokens",
        "token_count",
        "tokens",
    }
)

_SECRET_KEY_EXACT = frozenset(
    {
        "password",
        "passwd",
        "pwd",
        "pin",
        "passcode",
        "otp",
        "totp",
        "cvv",
        "token",
        "secret",
        "cookie",
        "cookies",
        "set_cookie",
        "authorization",
        "auth_header",
        "api_key",
        "apikey",
        "x_api_key",
        "access_token",
        "refresh_token",
        "id_token",
        "client_secret",
        "private_key",
        "secret_key",
        "signing_key",
        "session_token",
        "bearer_token",
        "credential",
        "credentials",
    }
)

_SECRET_KEY_SUFFIXES = (
    "_password",
    "_passwd",
    "_pin",
    "_passcode",
    "_otp",
    "_token",
    "_secret",
    "_cookie",
    "_api_key",
    "_apikey",
    "_private_key",
    "_secret_key",
    "_credential",
    "_credentials",
)

# Ordered from more specific structural patterns to general inline key-value rules.
_TEXT_PATTERNS: List[Tuple[Pattern[str], Any]] = [
    # PEM private keys
    (
        re.compile(
            r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
            re.IGNORECASE,
        ),
        "[REDACTED PRIVATE KEY]",
    ),
    # URLs containing embedded userinfo credentials for any URI scheme (scheme://user:pass@host)
    (
        re.compile(r"(?i)(\b[a-z][a-z0-9+.-]*://)([^\s/?#]+)(@[^\s/?#]+)"),
        r"\1" + REDACTED + r"\3",
    ),
    # Authorization headers (Bearer / Basic / Token)
    (
        re.compile(
            r"(?im)(\bauthorization\s*:\s*(?:bearer|basic|token)\s+)([^\s,;\"']+)"
        ),
        r"\1" + REDACTED,
    ),
    # Standalone Bearer <token>
    (
        re.compile(r"(?i)(\bbearer\s+)([A-Za-z0-9._~+/=-]{6,})"),
        r"\1" + REDACTED,
    ),
    # Cookie / Set-Cookie HTTP headers
    (
        re.compile(r"(?im)(\b(?:set-)?cookie\s*:\s*)([^\r\n]+)"),
        r"\1" + REDACTED,
    ),
    # JSON-style "key": "value" or numeric value
    (
        re.compile(
            r'(?i)(["\'](?:[a-z0-9_.-]*?(?:password|passwd|pwd|pin|passcode|otp|token|secret|cookie|api[_-]?key|authorization|private[_-]?key))["\']\s*:\s*)(?:"([^"\\]*(?:\\.[^"\\]*)*)"|\'([^\'\\]*(?:\\.[^\'\\]*)*)\'|-?\d+(?:\.\d+)?)'
        ),
        lambda m: (
            m.group(0)
            if _normalize_key(m.group(1).split(":")[0].strip(" \"'")) in _TOKEN_COUNT_ALLOWLIST
            else f'{m.group(1)}"{REDACTED}"'
        ),
    ),
    # Key=value or key: value in CLI args, env dumps, headers, or URLs
    (
        re.compile(
            r"(?i)(\b(?:password|passwd|pwd|pin|passcode|otp|token|secret|cookie|set-cookie|api[_-]?key|apikey|x-api-key|access_token|refresh_token|client_secret)\s*[=:]\s*)([^\s,;\"'&]+)"
        ),
        r"\1" + REDACTED,
    ),
    (
        re.compile(
            r"(?i)(\bauthorization\s*[=:]\s*(?!(?:bearer|basic|token)\b))([^\s,;\"'&]+)"
        ),
        r"\1" + REDACTED,
    ),
    # Common API key / token formats
    (re.compile(r"\bsk-(?:proj-|ant-|live-|test-)?[A-Za-z0-9_-]{16,}\b"), REDACTED),
    (re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"), REDACTED),
    (re.compile(r"\bgithub_pat_[A-Za-z0-9_]{20,}\b"), REDACTED),
    (re.compile(r"\bAIza[0-9A-Za-z_-]{20,}\b"), REDACTED),
    (re.compile(r"\bAKIA[0-9A-Z]{16}\b"), REDACTED),
    (re.compile(r"\bxox[baprs]-[0-9A-Za-z-]{10,}\b"), REDACTED),
    # JWTs (three base64url segments starting with eyJ)
    (re.compile(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"), REDACTED),
]


def _normalize_key(key: str) -> str:
    return re.sub(r"[^a-z0-9]+", "_", key.lower()).strip("_")


def is_secret_key(key: str) -> bool:
    """Return True if a mapping key name looks like a credential or secret."""
    norm = _normalize_key(key)
    if not norm or norm in _TOKEN_COUNT_ALLOWLIST:
        return False
    if norm in _SECRET_KEY_EXACT:
        return True
    return norm.endswith(_SECRET_KEY_SUFFIXES)


def redact_text(text: str, max_len: int = 0) -> str:
    """Redact known secret patterns from text and optionally truncate."""
    if not isinstance(text, str):
        text = str(text)
    cleaned = text
    for pattern, repl in _TEXT_PATTERNS:
        cleaned = pattern.sub(repl, cleaned)
    if max_len > 0 and len(cleaned) > max_len:
        if max_len <= 3:
            return cleaned[:max_len]
        return cleaned[: max_len - 3] + "..."
    return cleaned


def redact_value(value: Any, max_str_len: int = 0) -> Any:
    """Recursively redact secret keys and secret string patterns in JSON-like objects."""
    if isinstance(value, dict):
        out: Dict[str, Any] = {}
        for raw_key, item in value.items():
            key_str = str(raw_key)
            if is_secret_key(key_str) and not isinstance(item, bool) and item is not None:
                out[key_str] = REDACTED
            else:
                out[key_str] = redact_value(item, max_str_len=max_str_len)
        return out
    if isinstance(value, list):
        return [redact_value(v, max_str_len=max_str_len) for v in value]
    if isinstance(value, tuple):
        return [redact_value(v, max_str_len=max_str_len) for v in value]
    if isinstance(value, str):
        return redact_text(value, max_len=max_str_len)
    return value
