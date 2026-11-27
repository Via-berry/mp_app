"""OmniHub 动作与候选资源持久化存储（插件自有 SQLite，支持线程/进程安全与原子一次性认领）。"""

from __future__ import annotations

import json
import re
import secrets
import sqlite3
import threading
import time
from pathlib import Path
from typing import Any, Callable, Optional

from .omnihub_client import (
    NormalizedCandidate,
    sanitize_model_text,
    validate_share_url,
    collect_offline_urls,
)

ACTION_SCHEMA_VERSION = 1
ACTION_ID_RE = re.compile(r"^ohact_[a-z0-9_]{1,58}$")
CANDIDATE_ID_RE = re.compile(r"^ohcand_[a-z0-9_]{4,120}$")
TOKEN_RE = re.compile(r"^\S+$")

VALID_ACTION_STATES = frozenset({
    "proposed",
    "claimed",
    "executing",
    "succeeded",
    "failed",
    "expired",
    "cancelled",
})
TERMINAL_RESULT_STATES = frozenset({"succeeded", "failed"})
VALID_MEDIA_TYPES = frozenset({"movie", "tv"})
VALID_SOURCES = frozenset({"dian115", "pansou"})


class ActionStoreError(Exception):
    """动作存储与状态机业务错误，携带稳定安全的 HTTP 状态与错误分类。"""

    def __init__(self, status_code: int, error_category: str, message: str) -> None:
        super().__init__(message)
        self.status_code = status_code
        self.error_category = error_category
        self.message = message

    def to_payload(self) -> dict[str, Any]:
        """构造不含敏感信息的安全错误响应体。"""
        return {
            "error_category": self.error_category,
            "message": self.message,
        }


class ActionNotFoundError(ActionStoreError):
    """动作不存在或归属人不匹配（两者返回完全一致的错误以避免存在性探测）。"""

    def __init__(self) -> None:
        super().__init__(404, "action_not_found", "动作不存在或无权访问")


class ActionExpiredError(ActionStoreError):
    """动作已过期。"""

    def __init__(self) -> None:
        super().__init__(410, "action_expired", "动作已过期，请重新检索并生成确认动作")


class ActionCancelledError(ActionStoreError):
    """动作已取消。"""

    def __init__(self) -> None:
        super().__init__(409, "action_cancelled", "动作已取消")


class ActionAlreadyClaimedError(ActionStoreError):
    """动作已被认领执行。"""

    def __init__(self) -> None:
        super().__init__(409, "action_already_claimed", "动作已被认领，不能重复认领")


class ActionAlreadyCompletedError(ActionStoreError):
    """动作已处于终态。"""

    def __init__(self) -> None:
        super().__init__(409, "action_already_completed", "动作已执行完成，不能重复修改状态")


class ActionValidationError(ActionStoreError):
    """输入或状态流转校验失败。"""

    def __init__(self, error_category: str, message: str, status_code: int = 422) -> None:
        super().__init__(status_code, error_category, message)


def is_valid_action_id(action_id: Optional[str]) -> bool:
    """校验 action_id 是否符合 ohact_[a-z0-9_]{1,58} 契约规范。"""
    return bool(action_id and ACTION_ID_RE.fullmatch(action_id))


def format_action_marker(action_id: str) -> str:
    """构造客户端可识别的共享动作标记。"""
    if not is_valid_action_id(action_id):
        raise ActionValidationError("invalid_action_id", "非法的 action_id 格式")
    return f"[omnihub-action:{action_id}]"


def _normalize_user_id(user_id: Optional[str]) -> str:
    """规范化用户标识并拒绝空值。"""
    uid = str(user_id or "").strip()
    if not uid:
        raise ActionValidationError("missing_user_context", "缺少当前用户上下文", status_code=401)
    return uid


def _normalize_session_id(session_id: Optional[str]) -> str:
    """规范化会话标识并拒绝空值。"""
    sid = str(session_id or "").strip()
    if not sid:
        raise ActionValidationError("missing_session_context", "缺少当前会话上下文", status_code=400)
    return sid


def _validate_token_str(field: str, value: Any, *, min_len: int = 1, max_len: int = 64) -> str:
    """校验无空白、无控制字符的短标识字段。"""
    if not isinstance(value, str):
        raise ActionValidationError("invalid_result_payload", f"字段 {field} 必须是字符串")
    if not value.strip() or not TOKEN_RE.fullmatch(value):
        raise ActionValidationError("invalid_result_payload", f"字段 {field} 不能包含空白字符")
    if any(ord(ch) < 0x20 or ord(ch) == 0x7F or (0x80 <= ord(ch) <= 0x9F) for ch in value):
        raise ActionValidationError("invalid_result_payload", f"字段 {field} 包含非法控制字符")
    if not (min_len <= len(value) <= max_len):
        raise ActionValidationError("invalid_result_payload", f"字段 {field} 长度超出限制")
    return value


def validate_result_payload(action_id: str, raw: dict[str, Any]) -> dict[str, Any]:
    """严格按 omnihub-agent-action-result.schema.json 校验并清洗结果回传报文。"""
    if not isinstance(raw, dict):
        raise ActionValidationError("invalid_result_payload", "请求体必须是 JSON 对象")

    schema_version = raw.get("schema_version")
    if isinstance(schema_version, bool) or schema_version != ACTION_SCHEMA_VERSION:
        raise ActionValidationError("unsupported_schema_version", "不支持的契约版本")

    body_action_id = raw.get("action_id")
    if not is_valid_action_id(body_action_id):
        raise ActionValidationError("invalid_action_id", "非法的 action_id 格式")
    if body_action_id != action_id:
        raise ActionValidationError("action_id_mismatch", "路径与请求体中的 action_id 不一致")

    state = raw.get("state")
    if state not in TERMINAL_RESULT_STATES:
        raise ActionValidationError(
            "invalid_state_transition",
            "结果上报仅接受 succeeded 或 failed 终态",
        )

    success = raw.get("success")
    if not isinstance(success, bool):
        raise ActionValidationError("invalid_result_payload", "字段 success 必须是布尔值")
    if (state == "succeeded" and not success) or (state == "failed" and success):
        raise ActionValidationError(
            "invalid_state_transition",
            "state 与 success 布尔语义冲突",
        )

    stage = _validate_token_str("stage", raw.get("stage"), min_len=1, max_len=64)
    error_category_raw = raw.get("error_category")
    error_category: Optional[str] = None
    if error_category_raw is not None:
        error_category = _validate_token_str(
            "error_category", error_category_raw, min_len=1, max_len=64
        )

    message = sanitize_model_text(raw.get("message"), max_len=512, allow_newlines=True)
    if not message:
        raise ActionValidationError("invalid_result_payload", "字段 message 不能为空")

    added_count = raw.get("added_count")
    already_exists_count = raw.get("already_exists_count")
    if isinstance(added_count, bool) or not isinstance(added_count, int) or added_count < 0:
        raise ActionValidationError("invalid_result_payload", "字段 added_count 必须是非负整数")
    if (
        isinstance(already_exists_count, bool)
        or not isinstance(already_exists_count, int)
        or already_exists_count < 0
    ):
        raise ActionValidationError("invalid_result_payload", "字段 already_exists_count 必须是非负整数")

    transferred_dir_raw = raw.get("transferred_directory")
    transferred_directory: Optional[str] = None
    if transferred_dir_raw is not None:
        cleaned_dir = sanitize_model_text(transferred_dir_raw, max_len=256, allow_newlines=False)
        if not cleaned_dir:
            raise ActionValidationError("invalid_result_payload", "字段 transferred_directory 不能为空白")
        transferred_directory = cleaned_dir

    return {
        "schema_version": ACTION_SCHEMA_VERSION,
        "action_id": action_id,
        "state": state,
        "stage": stage,
        "success": success,
        "error_category": error_category,
        "message": message,
        "added_count": added_count,
        "already_exists_count": already_exists_count,
        "transferred_directory": transferred_directory,
    }


class ActionStore:
    """基于插件自有 SQLite 数据库的候选缓存与动作状态机存储。"""

    def __init__(
        self,
        db_path: Path,
        *,
        clock: Callable[[], int] = lambda: int(time.time()),
    ) -> None:
        self.db_path = Path(db_path)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._clock = clock
        self._lock = threading.RLock()
        self._init_schema()

    def _connect(self) -> sqlite3.Connection:
        """创建短连接并配置 WAL 与锁等待超时，避免跨线程/进程句柄共享冲突。"""
        conn = sqlite3.connect(
            str(self.db_path),
            timeout=10.0,
            isolation_level=None,
            check_same_thread=False,
        )
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA busy_timeout=5000")
        return conn

    def _init_schema(self) -> None:
        """初始化插件自有表结构与索引。"""
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("PRAGMA journal_mode=WAL")
                conn.execute("BEGIN IMMEDIATE")
                conn.execute(
                    """
                    CREATE TABLE IF NOT EXISTS omnihub_candidates (
                        candidate_id TEXT PRIMARY KEY,
                        owner_user_id TEXT NOT NULL,
                        session_id TEXT NOT NULL,
                        source TEXT NOT NULL,
                        media_json TEXT NOT NULL,
                        candidate_json TEXT NOT NULL,
                        execution_json TEXT NOT NULL,
                        fallback_reason TEXT,
                        created_at INTEGER NOT NULL,
                        expires_at INTEGER NOT NULL
                    )
                    """
                )
                conn.execute(
                    "CREATE INDEX IF NOT EXISTS idx_omnihub_candidates_owner_exp "
                    "ON omnihub_candidates(owner_user_id, expires_at)"
                )
                conn.execute(
                    """
                    CREATE TABLE IF NOT EXISTS omnihub_actions (
                        action_id TEXT PRIMARY KEY,
                        owner_user_id TEXT NOT NULL,
                        session_id TEXT NOT NULL,
                        state TEXT NOT NULL,
                        source TEXT NOT NULL,
                        media_json TEXT NOT NULL,
                        candidate_json TEXT NOT NULL,
                        operation_json TEXT NOT NULL,
                        risk_json TEXT NOT NULL,
                        execution_json TEXT NOT NULL,
                        fallback_reason TEXT,
                        claim_token TEXT,
                        claim_version INTEGER NOT NULL DEFAULT 0,
                        result_json TEXT,
                        created_at INTEGER NOT NULL,
                        updated_at INTEGER NOT NULL,
                        expires_at INTEGER NOT NULL
                    )
                    """
                )
                conn.execute(
                    "CREATE INDEX IF NOT EXISTS idx_omnihub_actions_owner_state "
                    "ON omnihub_actions(owner_user_id, state)"
                )
                conn.execute(
                    "CREATE INDEX IF NOT EXISTS idx_omnihub_actions_expires "
                    "ON omnihub_actions(expires_at)"
                )
                conn.execute("COMMIT")
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

    def save_candidates(
        self,
        *,
        owner_user_id: str,
        session_id: str,
        media: dict[str, Any],
        candidates: list[NormalizedCandidate],
        ttl_seconds: int,
        fallback_reason: Optional[str] = None,
    ) -> list[dict[str, Any]]:
        """持久化本轮搜索产出的候选资源，返回仅含安全字段的展示列表。"""
        uid = _normalize_user_id(owner_user_id)
        sid = _normalize_session_id(session_id)
        now = int(self._clock())
        expires_at = now + max(60, int(ttl_seconds))

        tmdb_id = int(media.get("tmdb_id") or 0)
        media_type = str(media.get("media_type") or "movie")
        if tmdb_id <= 0 or media_type not in VALID_MEDIA_TYPES:
            raise ActionValidationError("invalid_media", "缺少合法的媒体元数据")

        safe_media = {
            "tmdb_id": tmdb_id,
            "media_type": media_type,
            "title": sanitize_model_text(media.get("title"), max_len=256) or "未知媒体",
            "year": media.get("year"),
            "season": media.get("season"),
        }
        safe_fallback = (
            sanitize_model_text(fallback_reason, max_len=512, allow_newlines=True)
            if fallback_reason
            else None
        ) or None

        summaries: list[dict[str, Any]] = []
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                conn.execute("DELETE FROM omnihub_candidates WHERE expires_at <= ?", (now,))
                for item in candidates:
                    # 每次存储生成唯一不透明 candidate_id，避免跨用户或跨会话碰撞
                    opaque_id = f"ohcand_{secrets.token_hex(10)}"
                    item.candidate_id = opaque_id
                    contract_candidate = item.to_contract_candidate()
                    execution_payload = item.to_execution_payload()
                    conn.execute(
                        """
                        INSERT INTO omnihub_candidates (
                            candidate_id, owner_user_id, session_id, source,
                            media_json, candidate_json, execution_json, fallback_reason,
                            created_at, expires_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            opaque_id,
                            uid,
                            sid,
                            item.source,
                            json.dumps(safe_media, ensure_ascii=False),
                            json.dumps(contract_candidate, ensure_ascii=False),
                            json.dumps(execution_payload, ensure_ascii=False),
                            safe_fallback,
                            now,
                            expires_at,
                        ),
                    )
                    summaries.append(item.to_safe_summary())
                conn.execute("COMMIT")
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()
        return summaries

    def prepare_action(
        self,
        *,
        candidate_id: str,
        owner_user_id: str,
        session_id: str,
        operation: str,
        ttl_seconds: int,
    ) -> dict[str, Any]:
        """基于已缓存候选创建归属当前用户的待确认动作；不执行任何解锁或转存。"""
        uid = _normalize_user_id(owner_user_id)
        sid = _normalize_session_id(session_id)
        if operation != "unlock_and_transfer":
            raise ActionValidationError("unsupported_operation", "当前仅支持 unlock_and_transfer 操作")
        clean_cand_id = str(candidate_id or "").strip()
        if not CANDIDATE_ID_RE.fullmatch(clean_cand_id):
            raise ActionValidationError("invalid_candidate_id", "无效的 candidate_id 格式")

        now = int(self._clock())
        expires_at = now + max(60, min(3600, int(ttl_seconds)))
        action_id = f"ohact_{secrets.token_hex(12)}"

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = conn.execute(
                    """
                    SELECT * FROM omnihub_candidates
                    WHERE candidate_id = ? AND owner_user_id = ?
                    """,
                    (clean_cand_id, uid),
                ).fetchone()
                if row is None:
                    raise ActionValidationError(
                        "candidate_not_found",
                        "未找到对应候选资源，请重新检索后再准备动作",
                        status_code=404,
                    )
                if int(row["expires_at"]) <= now:
                    conn.execute("DELETE FROM omnihub_candidates WHERE candidate_id = ?", (clean_cand_id,))
                    conn.execute("COMMIT")
                    raise ActionValidationError(
                        "candidate_expired",
                        "候选资源已过期，请重新检索后再准备动作",
                        status_code=410,
                    )

                media = json.loads(row["media_json"])
                candidate = json.loads(row["candidate_json"])
                execution = json.loads(row["execution_json"])
                source = str(row["source"])
                fallback_reason = row["fallback_reason"]

                # 确保 execution 链接始终经过安全清洗
                if execution.get("share_url"):
                    execution["share_url"] = validate_share_url(execution.get("share_url"))
                execution["offline_urls"] = collect_offline_urls(
                    magnet_urls=execution.get("offline_urls") or []
                )

                operation_obj = {
                    "kind": "unlock_and_transfer",
                    "target": "pan115",
                    "directory_kind": media["media_type"],
                }
                unlock_cost = max(0, int(candidate.get("unlock_cost") or 0))
                risk_obj = {
                    "spends_points": unlock_cost > 0,
                    "writes_remote_files": True,
                }

                conn.execute(
                    """
                    INSERT INTO omnihub_actions (
                        action_id, owner_user_id, session_id, state, source,
                        media_json, candidate_json, operation_json, risk_json,
                        execution_json, fallback_reason, claim_token, claim_version,
                        result_json, created_at, updated_at, expires_at
                    ) VALUES (?, ?, ?, 'proposed', ?, ?, ?, ?, ?, ?, ?, NULL, 0, NULL, ?, ?, ?)
                    """,
                    (
                        action_id,
                        uid,
                        sid,
                        source,
                        json.dumps(media, ensure_ascii=False),
                        json.dumps(candidate, ensure_ascii=False),
                        json.dumps(operation_obj, ensure_ascii=False),
                        json.dumps(risk_obj, ensure_ascii=False),
                        json.dumps(execution, ensure_ascii=False),
                        fallback_reason,
                        now,
                        now,
                        expires_at,
                    ),
                )
                conn.execute("COMMIT")
            except ActionStoreError:
                conn.execute("ROLLBACK")
                raise
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

        return {
            "action_id": action_id,
            "marker": format_action_marker(action_id),
            "state": "proposed",
            "media": media,
            "candidate": candidate,
            "operation": operation_obj,
            "risk": risk_obj,
            "points_cost": unlock_cost,
            "expires_at": expires_at,
            "fallback_reason": fallback_reason,
        }

    def get_action_detail(self, *, action_id: str, owner_user_id: str) -> dict[str, Any]:
        """按 action_id 读取当前用户拥有的动作详情（不含任何执行期链接、提取码或凭据）。"""
        uid = _normalize_user_id(owner_user_id)
        if not is_valid_action_id(action_id):
            raise ActionNotFoundError()
        now = int(self._clock())

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = conn.execute(
                    "SELECT * FROM omnihub_actions WHERE action_id = ? AND owner_user_id = ?",
                    (action_id, uid),
                ).fetchone()
                if row is None:
                    conn.execute("ROLLBACK")
                    raise ActionNotFoundError()

                state = str(row["state"])
                updated_at = int(row["updated_at"])
                expires_at = int(row["expires_at"])
                if state == "proposed" and now >= expires_at:
                    conn.execute(
                        """
                        UPDATE omnihub_actions
                        SET state = 'expired', updated_at = ?
                        WHERE action_id = ? AND owner_user_id = ? AND state = 'proposed' AND expires_at <= ?
                        """,
                        (now, action_id, uid, now),
                    )
                    state = "expired"
                    updated_at = now
                conn.execute("COMMIT")
            except ActionStoreError:
                raise
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

        return {
            "schema_version": ACTION_SCHEMA_VERSION,
            "action_id": str(row["action_id"]),
            "state": state,
            "media": json.loads(row["media_json"]),
            "candidate": json.loads(row["candidate_json"]),
            "operation": json.loads(row["operation_json"]),
            "risk": json.loads(row["risk_json"]),
            "expires_at": expires_at,
            "fallback_reason": row["fallback_reason"],
            "updated_at": updated_at,
        }

    def claim_action(self, *, action_id: str, owner_user_id: str) -> dict[str, Any]:
        """原子一次性认领动作：校验归属人与未过期 proposed 状态，生成一次性 claim_token。"""
        uid = _normalize_user_id(owner_user_id)
        if not is_valid_action_id(action_id):
            raise ActionNotFoundError()
        now = int(self._clock())

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = conn.execute(
                    "SELECT * FROM omnihub_actions WHERE action_id = ? AND owner_user_id = ?",
                    (action_id, uid),
                ).fetchone()
                if row is None:
                    conn.execute("ROLLBACK")
                    raise ActionNotFoundError()

                state = str(row["state"])
                expires_at = int(row["expires_at"])
                if state == "proposed" and now >= expires_at:
                    conn.execute(
                        """
                        UPDATE omnihub_actions
                        SET state = 'expired', updated_at = ?
                        WHERE action_id = ? AND owner_user_id = ? AND state = 'proposed' AND expires_at <= ?
                        """,
                        (now, action_id, uid, now),
                    )
                    conn.execute("COMMIT")
                    raise ActionExpiredError()
                if state == "expired":
                    conn.execute("ROLLBACK")
                    raise ActionExpiredError()
                if state == "cancelled":
                    conn.execute("ROLLBACK")
                    raise ActionCancelledError()
                if state in {"claimed", "executing"}:
                    conn.execute("ROLLBACK")
                    raise ActionAlreadyClaimedError()
                if state in {"succeeded", "failed"}:
                    conn.execute("ROLLBACK")
                    raise ActionAlreadyCompletedError()
                if state != "proposed":
                    conn.execute("ROLLBACK")
                    raise ActionValidationError("invalid_state", "动作当前状态不可认领", status_code=409)

                claim_token = f"ohclm_{secrets.token_hex(16)}"
                cursor = conn.execute(
                    """
                    UPDATE omnihub_actions
                    SET state = 'claimed',
                        claim_token = ?,
                        claim_version = claim_version + 1,
                        updated_at = ?
                    WHERE action_id = ?
                      AND owner_user_id = ?
                      AND state = 'proposed'
                      AND expires_at > ?
                    """,
                    (claim_token, now, action_id, uid, now),
                )
                if cursor.rowcount != 1:
                    conn.execute("ROLLBACK")
                    raise ActionAlreadyClaimedError()

                updated_row = conn.execute(
                    "SELECT * FROM omnihub_actions WHERE action_id = ? AND owner_user_id = ?",
                    (action_id, uid),
                ).fetchone()
                conn.execute("COMMIT")
            except ActionStoreError:
                raise
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

        assert updated_row is not None
        return {
            "schema_version": ACTION_SCHEMA_VERSION,
            "action_id": str(updated_row["action_id"]),
            "state": "claimed",
            "source": str(updated_row["source"]),
            "claim_token": str(updated_row["claim_token"]),
            "claim_version": int(updated_row["claim_version"]),
            "expires_at": int(updated_row["expires_at"]),
            "media": json.loads(updated_row["media_json"]),
            "operation": json.loads(updated_row["operation_json"]),
            "risk": json.loads(updated_row["risk_json"]),
            "execution": json.loads(updated_row["execution_json"]),
        }

    def submit_result(
        self,
        *,
        action_id: str,
        owner_user_id: str,
        payload: dict[str, Any],
    ) -> dict[str, Any]:
        """幂等提交动作执行结果（仅接受 succeeded/failed 终态，严格校验归属人）。"""
        uid = _normalize_user_id(owner_user_id)
        if not is_valid_action_id(action_id):
            raise ActionNotFoundError()
        normalized = validate_result_payload(action_id, payload)
        provided_claim_token = payload.get("claim_token") if isinstance(payload, dict) else None
        now = int(self._clock())

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = conn.execute(
                    "SELECT * FROM omnihub_actions WHERE action_id = ? AND owner_user_id = ?",
                    (action_id, uid),
                ).fetchone()
                if row is None:
                    conn.execute("ROLLBACK")
                    raise ActionNotFoundError()

                state = str(row["state"])
                expires_at = int(row["expires_at"])
                if state in TERMINAL_RESULT_STATES:
                    stored_result = json.loads(row["result_json"]) if row["result_json"] else None
                    if (
                        stored_result is not None
                        and stored_result.get("state") == normalized["state"]
                        and stored_result.get("success") == normalized["success"]
                    ):
                        conn.execute("COMMIT")
                        return stored_result
                    conn.execute("ROLLBACK")
                    raise ActionAlreadyCompletedError()

                if state == "proposed" and now >= expires_at:
                    conn.execute(
                        """
                        UPDATE omnihub_actions
                        SET state = 'expired', updated_at = ?
                        WHERE action_id = ? AND owner_user_id = ? AND state = 'proposed' AND expires_at <= ?
                        """,
                        (now, action_id, uid, now),
                    )
                    conn.execute("COMMIT")
                    raise ActionExpiredError()
                if state == "expired":
                    conn.execute("ROLLBACK")
                    raise ActionExpiredError()
                if state == "cancelled":
                    conn.execute("ROLLBACK")
                    raise ActionCancelledError()
                if state == "proposed":
                    conn.execute("ROLLBACK")
                    raise ActionValidationError(
                        "action_not_claimed",
                        "动作尚未被认领，无法提交执行结果",
                        status_code=409,
                    )
                if state not in {"claimed", "executing"}:
                    conn.execute("ROLLBACK")
                    raise ActionValidationError(
                        "invalid_state_transition",
                        "动作当前状态不允许回传结果",
                        status_code=409,
                    )

                if provided_claim_token is not None:
                    stored_token = str(row["claim_token"] or "")
                    if not isinstance(provided_claim_token, str) or not secrets.compare_digest(
                        provided_claim_token, stored_token
                    ):
                        conn.execute("ROLLBACK")
                        raise ActionValidationError(
                            "invalid_claim_token",
                            "认领令牌不匹配",
                            status_code=409,
                        )

                cursor = conn.execute(
                    """
                    UPDATE omnihub_actions
                    SET state = ?, result_json = ?, updated_at = ?
                    WHERE action_id = ? AND owner_user_id = ? AND state IN ('claimed', 'executing')
                    """,
                    (
                        normalized["state"],
                        json.dumps(normalized, ensure_ascii=False),
                        now,
                        action_id,
                        uid,
                    ),
                )
                if cursor.rowcount != 1:
                    conn.execute("ROLLBACK")
                    raise ActionAlreadyCompletedError()
                conn.execute("COMMIT")
            except ActionStoreError:
                raise
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

        return normalized

    def cancel_action(self, *, action_id: str, owner_user_id: str) -> dict[str, Any]:
        """取消尚未终结的动作（供取消场景与单测使用）。"""
        uid = _normalize_user_id(owner_user_id)
        if not is_valid_action_id(action_id):
            raise ActionNotFoundError()
        now = int(self._clock())

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = conn.execute(
                    "SELECT * FROM omnihub_actions WHERE action_id = ? AND owner_user_id = ?",
                    (action_id, uid),
                ).fetchone()
                if row is None:
                    conn.execute("ROLLBACK")
                    raise ActionNotFoundError()

                state = str(row["state"])
                expires_at = int(row["expires_at"])
                if state == "proposed" and now >= expires_at:
                    conn.execute(
                        "UPDATE omnihub_actions SET state = 'expired', updated_at = ? WHERE action_id = ?",
                        (now, action_id),
                    )
                    conn.execute("COMMIT")
                    raise ActionExpiredError()
                if state == "expired":
                    conn.execute("ROLLBACK")
                    raise ActionExpiredError()
                if state == "cancelled":
                    conn.execute("COMMIT")
                    return {"action_id": action_id, "state": "cancelled"}
                if state in TERMINAL_RESULT_STATES:
                    conn.execute("ROLLBACK")
                    raise ActionAlreadyCompletedError()

                conn.execute(
                    """
                    UPDATE omnihub_actions
                    SET state = 'cancelled', updated_at = ?
                    WHERE action_id = ? AND owner_user_id = ?
                    """,
                    (now, action_id, uid),
                )
                conn.execute("COMMIT")
                return {"action_id": action_id, "state": "cancelled"}
            except ActionStoreError:
                raise
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

    def cleanup(self, *, retention_seconds: int = 86400) -> dict[str, int]:
        """清理过期候选并推进过期动作至 expired（绝不复活已过期动作）。"""
        now = int(self._clock())
        purge_before = now - max(60, int(retention_seconds))
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                expired_cur = conn.execute(
                    """
                    UPDATE omnihub_actions
                    SET state = 'expired', updated_at = ?
                    WHERE state = 'proposed' AND expires_at <= ?
                    """,
                    (now, now),
                )
                cand_cur = conn.execute(
                    "DELETE FROM omnihub_candidates WHERE expires_at <= ?",
                    (now,),
                )
                purged_cur = conn.execute(
                    """
                    DELETE FROM omnihub_actions
                    WHERE state IN ('expired', 'cancelled', 'succeeded', 'failed')
                      AND expires_at <= ?
                    """,
                    (purge_before,),
                )
                conn.execute("COMMIT")
                return {
                    "expired_actions": max(0, expired_cur.rowcount),
                    "purged_candidates": max(0, cand_cur.rowcount),
                    "purged_actions": max(0, purged_cur.rowcount),
                }
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

    def stats(self) -> dict[str, int]:
        """返回脱敏的动作与候选数量统计。"""
        now = int(self._clock())
        with self._lock:
            conn = self._connect()
            try:
                pending = conn.execute(
                    "SELECT COUNT(*) FROM omnihub_actions WHERE state = 'proposed' AND expires_at > ?",
                    (now,),
                ).fetchone()[0]
                claimed = conn.execute(
                    "SELECT COUNT(*) FROM omnihub_actions WHERE state IN ('claimed', 'executing')"
                ).fetchone()[0]
                candidates = conn.execute(
                    "SELECT COUNT(*) FROM omnihub_candidates WHERE expires_at > ?",
                    (now,),
                ).fetchone()[0]
                return {
                    "pending_actions": int(pending),
                    "active_claimed_actions": int(claimed),
                    "cached_candidates": int(candidates),
                }
            finally:
                conn.close()
