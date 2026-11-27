"""OmniHub 智能助手桥接插件（MoviePilot V3）：资源检索、动作提案、认领与结果回传。"""

from __future__ import annotations

import asyncio
from pathlib import Path
from typing import Annotated, Any, Dict, List, Optional, Tuple

from fastapi import Depends, HTTPException
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from app.db.oper.user import UserOper
from app.schemas.token import TokenPayload
from app.schemas.types import MediaType
from app.sdk.logging import logger
from app.sdk.plugin import _PluginBase
from app.sdk.security import verify_token

from .action_store import (
    ActionStore,
    ActionStoreError,
    ActionValidationError,
    is_valid_action_id,
)
from .omnihub_client import (
    DEFAULT_DIAN115_BASE_URL,
    DEFAULT_PANSOU_BASE_URL,
    DEFAULT_TIMEOUT_SECONDS,
    LEGACY_DIAN115_BASE_URL,
    LEGACY_PANSOU_BASE_URL,
    NormalizedCandidate,
    OmniHubClientError,
    OmniHubGatewayClient,
    deduplicate_and_rank_candidates,
    format_byte_size,
    normalize_base_url,
    normalize_dian115_shares,
    normalize_pansou_results,
    sanitize_model_text,
    sanitize_user_query,
)
from .tools import build_agent_tools

DEFAULT_ACTION_TTL_SECONDS = 600
MIN_ACTION_TTL_SECONDS = 60
MAX_ACTION_TTL_SECONDS = 3600

DEFAULT_MAX_CANDIDATES = 8
MIN_MAX_CANDIDATES = 1
MAX_MAX_CANDIDATES = 20

DEFAULT_CONFIG: Dict[str, Any] = {
    "enabled": False,
    "dian115_base_url": DEFAULT_DIAN115_BASE_URL,
    "pansou_base_url": DEFAULT_PANSOU_BASE_URL,
    "pansou_bearer_token": "",
    "action_ttl_seconds": DEFAULT_ACTION_TTL_SECONDS,
    "max_candidates": DEFAULT_MAX_CANDIDATES,
}


def _bounded_int(value: Any, default: int, minimum: int, maximum: int) -> int:
    """把输入转为限定范围内的整数，无效时回退默认值。"""
    if isinstance(value, bool):
        return default
    try:
        parsed = int(str(value).strip())
    except (TypeError, ValueError):
        return default
    return max(minimum, min(maximum, parsed))


def normalize_config(config: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """合并默认值并规范化插件配置。"""
    raw = dict(config or {})
    merged = dict(DEFAULT_CONFIG)
    merged.update({key: raw[key] for key in DEFAULT_CONFIG if key in raw and raw[key] is not None})

    merged["enabled"] = bool(merged.get("enabled", False))
    try:
        merged["dian115_base_url"] = normalize_base_url(
            merged.get("dian115_base_url"),
            DEFAULT_DIAN115_BASE_URL,
            legacy=LEGACY_DIAN115_BASE_URL,
        )
    except ValueError:
        merged["dian115_base_url"] = DEFAULT_DIAN115_BASE_URL

    try:
        merged["pansou_base_url"] = normalize_base_url(
            merged.get("pansou_base_url"),
            DEFAULT_PANSOU_BASE_URL,
            legacy=LEGACY_PANSOU_BASE_URL,
        )
    except ValueError:
        merged["pansou_base_url"] = DEFAULT_PANSOU_BASE_URL

    merged["pansou_bearer_token"] = str(merged.get("pansou_bearer_token") or "").strip()
    merged["action_ttl_seconds"] = _bounded_int(
        merged.get("action_ttl_seconds"),
        DEFAULT_ACTION_TTL_SECONDS,
        MIN_ACTION_TTL_SECONDS,
        MAX_ACTION_TTL_SECONDS,
    )
    merged["max_candidates"] = _bounded_int(
        merged.get("max_candidates"),
        DEFAULT_MAX_CANDIDATES,
        MIN_MAX_CANDIDATES,
        MAX_MAX_CANDIDATES,
    )
    return merged


async def require_authenticated_user(
    token: Annotated[TokenPayload, Depends(verify_token)],
) -> str:
    """经宿主 Bearer 鉴权校验并复核当前用户激活状态，返回标准化的字符串 user_id。"""
    if token.sub is None or token.sub <= 0:
        raise HTTPException(status_code=401, detail="请重新登录")
    user = await UserOper().async_get_by_id(token.sub)
    if user is None or not user.is_active:
        raise HTTPException(status_code=401, detail="用户不存在或未激活")
    return str(user.id)


class ActionMediaModel(BaseModel):
    """动作关联的 TMDB 媒体信息。"""

    tmdb_id: int = Field(ge=1)
    media_type: str
    title: str
    year: Optional[int] = None
    season: Optional[int] = None


class ActionCandidateModel(BaseModel):
    """安全的候选资源摘要（不含任何分享链接或提取码）。"""

    source: str
    candidate_id: str
    display_title: str
    resolution: Optional[str] = None
    video_codec: Optional[str] = None
    audio_codec: Optional[str] = None
    hdr: Optional[str] = None
    has_chinese_subtitle: bool
    size_bytes: int = Field(ge=0)
    use_count: int = Field(ge=0)
    unlock_cost: int = Field(ge=0)
    recommendation: str


class ActionOperationModel(BaseModel):
    """动作拟执行的操作定义。"""

    kind: str
    target: str
    directory_kind: str


class ActionRiskModel(BaseModel):
    """动作风险提示。"""

    spends_points: bool
    writes_remote_files: bool


class ActionDetailResponse(BaseModel):
    """GET /actions/{action_id} 响应模型，严格匹配 omnihub-agent-action.schema.json。"""

    schema_version: int = 1
    action_id: str
    state: str
    media: ActionMediaModel
    candidate: ActionCandidateModel
    operation: ActionOperationModel
    risk: ActionRiskModel
    expires_at: int
    fallback_reason: Optional[str] = None
    updated_at: Optional[int] = None


class ActionExecutionModel(BaseModel):
    """认领响应中供原生端消费的执行参数。"""

    share_id: str
    resource_id: Optional[str] = None
    share_kind: str
    file_name: Optional[str] = None
    season: Optional[int] = None
    share_url: Optional[str] = None
    receive_code: Optional[str] = None
    offline_urls: List[str] = Field(default_factory=list)
    expected_unlock_cost: int = Field(ge=0)


class ActionClaimResponse(BaseModel):
    """POST /actions/{action_id}/claim 响应模型，严格匹配 claim 契约。"""

    schema_version: int = 1
    action_id: str
    state: str
    source: str
    claim_token: str
    claim_version: int
    expires_at: int
    media: ActionMediaModel
    operation: ActionOperationModel
    risk: ActionRiskModel
    execution: ActionExecutionModel


class ActionResultRequest(BaseModel):
    """POST /actions/{action_id}/result 请求模型，允许附带可选 claim_token 校验。"""

    schema_version: int = Field(default=1)
    action_id: str
    state: str
    stage: str
    success: bool
    error_category: Optional[str] = None
    message: str
    added_count: int = Field(ge=0)
    already_exists_count: int = Field(ge=0)
    transferred_directory: Optional[str] = None
    claim_token: Optional[str] = None


class ActionResultResponse(BaseModel):
    """POST /actions/{action_id}/result 响应模型，严格匹配 result 契约。"""

    schema_version: int = 1
    action_id: str
    state: str
    stage: str
    success: bool
    error_category: Optional[str] = None
    message: str
    added_count: int = Field(ge=0)
    already_exists_count: int = Field(ge=0)
    transferred_directory: Optional[str] = None


class BridgeStatusResponse(BaseModel):
    """GET /status 健康与配置摘要（绝不返回 Bearer Token 或凭据）。"""

    enabled: bool
    dian115_base_url: str
    pansou_base_url: str
    pansou_bearer_configured: bool
    action_ttl_seconds: int
    max_candidates: int
    pending_actions: int
    active_claimed_actions: int
    cached_candidates: int


def _parse_subtitle_filter(subtitle: Optional[str]) -> bool:
    """解析字幕筛选开关，支持 chinese / 中字 / zh / true 等值。"""
    if subtitle is None:
        return False
    text = str(subtitle).strip().lower()
    return text in {"true", "1", "yes", "chinese", "zh", "zh-cn", "cn", "中字", "中文", "中文字幕"}


def _parse_size_gb(value: Optional[float]) -> Optional[int]:
    """将 GB 体积阈值转为非负字节数。"""
    if value is None or isinstance(value, bool):
        return None
    try:
        parsed = float(value)
    except (TypeError, ValueError):
        return None
    if parsed < 0:
        raise ActionValidationError("invalid_size_filter", "文件体积筛选不能为负数", status_code=400)
    return int(parsed * (1024 ** 3))


class OmniHubAgentBridge(_PluginBase):
    """OmniHub 智能助手桥接插件主类。"""

    plugin_name = "OmniHub 助手桥接"
    plugin_desc = (
        "为智能助手提供癫影115与PanSou资源检索、候选排序及115转存动作提案能力，"
        "支持原生客户端一次性认领与执行结果幂等回传。"
    )
    plugin_icon = "Moviepilot_A.png"
    plugin_version = "0.1.0"
    plugin_label = "网盘,115,AI,助手"
    plugin_author = "OmniHub Contributors"
    author_url = "https://github.com/jxxghp/MoviePilot-Plugins"
    plugin_config_prefix = "omnihubagentbridge_"
    plugin_order = 55
    auth_level = 1

    _enabled = False
    _config: Dict[str, Any]
    _store: Optional[ActionStore] = None
    _gateway_client: Optional[OmniHubGatewayClient] = None

    def __init__(self) -> None:
        """初始化宿主基类及默认配置副本。"""
        super().__init__()
        self._config = normalize_config(None)

    def init_plugin(self, config: Optional[Dict[str, Any]] = None) -> None:
        """读取配置并初始化插件自有 SQLite 存储与网关客户端。"""
        self._config = normalize_config(config)
        self._enabled = self._config["enabled"]
        self._store = ActionStore(Path(self.get_data_path()) / "omnihub_actions.db")
        self._gateway_client = OmniHubGatewayClient(
            dian115_base_url=self._config["dian115_base_url"],
            pansou_base_url=self._config["pansou_base_url"],
            pansou_bearer_token=self._config["pansou_bearer_token"],
            timeout_seconds=DEFAULT_TIMEOUT_SECONDS,
        )
        try:
            self._store.cleanup()
        except Exception as err:  # noqa: BLE001
            logger.warning(f"OmniHub 助手桥接：初始化清理过期动作失败（{type(err).__name__}）")

    def get_state(self) -> bool:
        """返回插件启用状态。"""
        return bool(self._enabled)

    @staticmethod
    def get_command() -> List[Dict[str, Any]]:
        """不注册远程消息命令。"""
        return []

    def get_api(self) -> List[Dict[str, Any]]:
        """注册需要认证的动作详情、认领、结果回传及脱敏状态接口。"""
        return [
            {
                "path": "/actions/{action_id}",
                "endpoint": self.api_get_action,
                "methods": ["GET"],
                "auth": "bear",
                "summary": "获取 OmniHub 动作详情",
                "response_model": ActionDetailResponse,
            },
            {
                "path": "/actions/{action_id}/claim",
                "endpoint": self.api_claim_action,
                "methods": ["POST"],
                "auth": "bear",
                "summary": "认领 OmniHub 待执行动作",
                "response_model": ActionClaimResponse,
            },
            {
                "path": "/actions/{action_id}/result",
                "endpoint": self.api_submit_result,
                "methods": ["POST"],
                "auth": "bear",
                "summary": "回传 OmniHub 动作执行结果",
                "response_model": ActionResultResponse,
            },
            {
                "path": "/status",
                "endpoint": self.api_status,
                "methods": ["GET"],
                "auth": "bear",
                "summary": "查询 OmniHub 桥接状态（不含凭据）",
                "response_model": BridgeStatusResponse,
            },
        ]

    def get_form(self) -> Tuple[List[Dict[str, Any]], Dict[str, Any]]:
        """返回配置表单与默认模型（Bearer Token 使用密码框避免明文回显）。"""
        form = [
            {
                "component": "VForm",
                "content": [
                    {
                        "component": "VRow",
                        "content": [
                            {
                                "component": "VCol",
                                "props": {"cols": 12, "md": 6},
                                "content": [
                                    {
                                        "component": "VSwitch",
                                        "props": {
                                            "model": "enabled",
                                            "label": "启用 OmniHub 助手桥接",
                                        },
                                    }
                                ],
                            }
                        ],
                    },
                    {
                        "component": "VRow",
                        "content": [
                            {
                                "component": "VCol",
                                "props": {"cols": 12, "md": 6},
                                "content": [
                                    {
                                        "component": "VTextField",
                                        "props": {
                                            "model": "dian115_base_url",
                                            "label": "癫影 115 网关地址",
                                            "placeholder": DEFAULT_DIAN115_BASE_URL,
                                        },
                                    }
                                ],
                            },
                            {
                                "component": "VCol",
                                "props": {"cols": 12, "md": 6},
                                "content": [
                                    {
                                        "component": "VTextField",
                                        "props": {
                                            "model": "pansou_base_url",
                                            "label": "PanSou 网关地址",
                                            "placeholder": DEFAULT_PANSOU_BASE_URL,
                                        },
                                    }
                                ],
                            },
                        ],
                    },
                    {
                        "component": "VRow",
                        "content": [
                            {
                                "component": "VCol",
                                "props": {"cols": 12, "md": 4},
                                "content": [
                                    {
                                        "component": "VTextField",
                                        "props": {
                                            "model": "pansou_bearer_token",
                                            "label": "PanSou Bearer Token（可选）",
                                            "type": "password",
                                            "autocomplete": "new-password",
                                        },
                                    }
                                ],
                            },
                            {
                                "component": "VCol",
                                "props": {"cols": 12, "md": 4},
                                "content": [
                                    {
                                        "component": "VTextField",
                                        "props": {
                                            "model": "action_ttl_seconds",
                                            "label": "动作有效期（秒，60-3600）",
                                            "type": "number",
                                        },
                                    }
                                ],
                            },
                            {
                                "component": "VCol",
                                "props": {"cols": 12, "md": 4},
                                "content": [
                                    {
                                        "component": "VTextField",
                                        "props": {
                                            "model": "max_candidates",
                                            "label": "单次最大候选数（1-20）",
                                            "type": "number",
                                        },
                                    }
                                ],
                            },
                        ],
                    },
                ],
            }
        ]
        # 默认配置副本中绝不暴露已保存密钥以外的默认密钥
        return form, dict(DEFAULT_CONFIG)

    def get_page(self) -> List[Dict[str, Any]]:
        """返回插件状态摘要页（仅展示脱敏运行状态）。"""
        stats = self._ensure_store().stats() if self._store is not None else {
            "pending_actions": 0,
            "active_claimed_actions": 0,
            "cached_candidates": 0,
        }
        status_text = (
            f"已启用 · 待确认动作 {stats['pending_actions']} · "
            f"已认领动作 {stats['active_claimed_actions']} · "
            f"有效候选缓存 {stats['cached_candidates']}"
            if self._enabled
            else "未启用"
        )
        return [
            {
                "component": "VAlert",
                "props": {
                    "type": "info" if self._enabled else "warning",
                    "variant": "tonal",
                    "text": status_text,
                },
            }
        ]

    def get_agent_tools(self) -> List[type]:
        """插件启用时向智能助手注册资源检索与动作准备工具。"""
        if not self._enabled:
            return []
        try:
            return build_agent_tools(self.__class__.__name__)
        except Exception as err:  # noqa: BLE001
            logger.debug(f"OmniHub 助手桥接：注册智能体工具失败：{type(err).__name__}")
            return []

    def stop_service(self) -> None:
        """停用插件运行态标志。"""
        self._enabled = False

    def _ensure_store(self) -> ActionStore:
        """延迟确保插件自有数据库已初始化。"""
        if self._store is None:
            self._store = ActionStore(Path(self.get_data_path()) / "omnihub_actions.db")
        return self._store

    def _ensure_gateway(self) -> OmniHubGatewayClient:
        """延迟确保网关客户端已初始化。"""
        if self._gateway_client is None:
            cfg = getattr(self, "_config", None) or normalize_config(None)
            self._gateway_client = OmniHubGatewayClient(
                dian115_base_url=cfg["dian115_base_url"],
                pansou_base_url=cfg["pansou_base_url"],
                pansou_bearer_token=cfg["pansou_bearer_token"],
                timeout_seconds=DEFAULT_TIMEOUT_SECONDS,
            )
        return self._gateway_client

    async def _resolve_media_identity(
        self,
        *,
        title: str,
        tmdb_id: Optional[int],
        media_type: str,
        season: Optional[int],
    ) -> Optional[Dict[str, Any]]:
        """当缺失 tmdb_id 时优先通过宿主媒体链或癫影 /api/search 解析合法 TMDB 身份。"""
        if tmdb_id is not None and tmdb_id > 0:
            return {
                "tmdb_id": int(tmdb_id),
                "media_type": media_type,
                "title": title,
                "year": None,
                "season": season,
            }

        # 1. 尝试宿主 MediaChain
        try:
            from app.chain.media import MediaChain

            target_mtype = MediaType.TV if media_type == "tv" else MediaType.MOVIE
            _, medias = await MediaChain().async_search(title=title, mtype=target_mtype)
            for media in medias or []:
                cand_tmdb = getattr(media, "tmdb_id", None)
                if cand_tmdb and int(cand_tmdb) > 0:
                    raw_year = getattr(media, "year", None)
                    year_val: Optional[int] = None
                    if raw_year is not None:
                        try:
                            parsed_y = int(str(raw_year).strip()[:4])
                            if 1800 <= parsed_y <= 2100:
                                year_val = parsed_y
                        except (TypeError, ValueError):
                            year_val = None
                    resolved_title = sanitize_model_text(
                        getattr(media, "title", None) or title, max_len=256
                    ) or title
                    return {
                        "tmdb_id": int(cand_tmdb),
                        "media_type": media_type,
                        "title": resolved_title,
                        "year": year_val,
                        "season": season,
                    }
        except Exception as err:  # noqa: BLE001
            logger.debug(f"OmniHub 宿主媒体解析回退到癫影搜索（{type(err).__name__}）")

        # 2. 回退到癫影 /api/search
        gateway = self._ensure_gateway()
        try:
            results = await gateway.search_dian115_media(query=title, page=1)
        except OmniHubClientError:
            results = []
        matched = None
        for entry in results:
            if not isinstance(entry, dict):
                continue
            cand_id = int(entry.get("tmdb_id") or 0)
            if cand_id <= 0:
                continue
            if str(entry.get("media_type") or "").strip().lower() == media_type:
                matched = entry
                break
            if matched is None:
                matched = entry
        if matched is None:
            return None

        year_val = None
        raw_year = matched.get("year")
        if raw_year is not None:
            try:
                parsed_y = int(str(raw_year).strip()[:4])
                if 1800 <= parsed_y <= 2100:
                    year_val = parsed_y
            except (TypeError, ValueError):
                year_val = None
        resolved_title = sanitize_model_text(matched.get("title") or title, max_len=256) or title
        return {
            "tmdb_id": int(matched["tmdb_id"]),
            "media_type": media_type,
            "title": resolved_title,
            "year": year_val,
            "season": season,
        }

    async def async_search_resources(
        self,
        *,
        user_id: str,
        session_id: str,
        title: str,
        tmdb_id: Optional[int] = None,
        media_type: str = "movie",
        season: Optional[int] = None,
        resolution: Optional[str] = None,
        subtitle: Optional[str] = None,
        min_size_gb: Optional[float] = None,
        max_size_gb: Optional[float] = None,
        limit: Optional[int] = None,
    ) -> Dict[str, Any]:
        """执行跨网关资源检索、标准化、去重与排序，并将安全候选存入插件库。"""
        clean_title = sanitize_user_query(title, max_len=200)
        if not clean_title:
            raise ActionValidationError("invalid_title", "检索片名不能为空", status_code=400)

        norm_type = str(media_type or "movie").strip().lower()
        if norm_type not in {"movie", "tv"}:
            raise ActionValidationError("invalid_media_type", "media_type 仅支持 movie 或 tv", status_code=400)

        if tmdb_id is not None:
            if isinstance(tmdb_id, bool) or not isinstance(tmdb_id, int) or tmdb_id <= 0:
                raise ActionValidationError("invalid_tmdb_id", "tmdb_id 必须是正整数", status_code=400)

        if season is not None:
            if isinstance(season, bool) or not isinstance(season, int) or not (0 <= season <= 1000):
                raise ActionValidationError("invalid_season", "season 必须位于 0..1000 之间", status_code=400)

        min_bytes = _parse_size_gb(min_size_gb)
        max_bytes = _parse_size_gb(max_size_gb)
        if min_bytes is not None and max_bytes is not None and max_bytes < min_bytes:
            raise ActionValidationError("invalid_size_filter", "max_size_gb 不能小于 min_size_gb", status_code=400)

        cfg = getattr(self, "_config", None) or normalize_config(None)
        max_allowed = int(cfg["max_candidates"])
        effective_limit = (
            max(1, min(max_allowed, int(limit)))
            if limit is not None and not isinstance(limit, bool)
            else max_allowed
        )

        resolved_media = await self._resolve_media_identity(
            title=clean_title,
            tmdb_id=tmdb_id,
            media_type=norm_type,
            season=season,
        )
        if resolved_media is None:
            return {
                "ok": False,
                "error": "unable_to_resolve_tmdb_id",
                "message": "未能解析到有效的 TMDB ID，请补充更精确的片名或直接提供 tmdb_id。",
                "candidates": [],
            }

        gateway = self._ensure_gateway()
        pansou_query = f"{resolved_media['title']} S{season:02d}" if (norm_type == "tv" and season is not None) else resolved_media["title"]

        dian_task = gateway.fetch_dian115_shares(
            tmdb_id=resolved_media["tmdb_id"],
            media_type=norm_type,
            season=season,
        )
        pansou_task = gateway.search_pansou(keyword=pansou_query)
        dian_res, pansou_res = await asyncio.gather(dian_task, pansou_task, return_exceptions=True)

        errors: List[str] = []
        raw_candidates: List[NormalizedCandidate] = []

        if isinstance(dian_res, Exception):
            errors.append(f"癫影115检索异常：{getattr(dian_res, 'category', type(dian_res).__name__)}")
        elif isinstance(dian_res, dict):
            shares = dian_res.get("shares") if isinstance(dian_res.get("shares"), list) else []
            raw_candidates.extend(normalize_dian115_shares(shares, fallback_title=resolved_media["title"]))

        if isinstance(pansou_res, Exception):
            errors.append(f"PanSou检索异常：{getattr(pansou_res, 'category', type(pansou_res).__name__)}")
        elif isinstance(pansou_res, dict):
            raw_candidates.extend(normalize_pansou_results(pansou_res, fallback_title=resolved_media["title"]))

        ranked = deduplicate_and_rank_candidates(
            raw_candidates,
            season=season,
            resolution=resolution,
            chinese_subtitle_only=_parse_subtitle_filter(subtitle),
            min_size_bytes=min_bytes,
            max_size_bytes=max_bytes,
            limit=effective_limit,
        )

        fallback_reason = "；".join(errors) if (errors and ranked) else None
        store = self._ensure_store()
        summaries = store.save_candidates(
            owner_user_id=user_id,
            session_id=session_id,
            media=resolved_media,
            candidates=ranked,
            ttl_seconds=int(cfg["action_ttl_seconds"]),
            fallback_reason=fallback_reason,
        )

        return {
            "ok": True,
            "media": resolved_media,
            "total_found": len(summaries),
            "candidates": summaries,
            "warnings": errors,
            "next_step": (
                "请向用户展示候选资源摘要；用户确认某一项后，调用 omnihub_prepare_action 生成待确认动作。"
                if summaries
                else "未检索到符合条件的 115 或离线候选资源，可放宽分辨率/字幕/体积筛选后重试。"
            ),
        }

    def prepare_action(
        self,
        *,
        user_id: str,
        session_id: str,
        candidate_id: str,
        operation: str = "unlock_and_transfer",
    ) -> Dict[str, Any]:
        """创建归属当前用户与会话的待确认动作，返回 marker、费用、过期时间与 ask_user_choice 提示。"""
        cfg = getattr(self, "_config", None) or normalize_config(None)
        store = self._ensure_store()
        prepared = store.prepare_action(
            candidate_id=candidate_id,
            owner_user_id=user_id,
            session_id=session_id,
            operation=operation,
            ttl_seconds=int(cfg["action_ttl_seconds"]),
        )
        media = prepared["media"]
        candidate = prepared["candidate"]
        points_cost = prepared["points_cost"]
        size_text = format_byte_size(int(candidate.get("size_bytes") or 0))
        cost_text = f"预计消耗 {points_cost} 积分" if points_cost > 0 else "免积分"
        summary = sanitize_model_text(
            f"{media['title']} · {candidate['display_title']}（{size_text}，{cost_text}），目标：115网盘",
            max_len=320,
        )
        action_id = prepared["action_id"]
        marker = prepared["marker"]

        return {
            "ok": True,
            "action_id": action_id,
            "marker": marker,
            "state": prepared["state"],
            "summary": summary,
            "media": media,
            "candidate": candidate,
            "operation": prepared["operation"],
            "risk": prepared["risk"],
            "points_cost": points_cost,
            "expires_at": prepared["expires_at"],
            "fallback_reason": prepared["fallback_reason"],
            "ask_user_choice_hint": {
                "recommended": True,
                "instruction": (
                    f"请在回复中保留标记 {marker} 以便客户端展示交互卡片，"
                    "并使用 ask_user_choice 或引导用户在客户端点击确认后再执行转存。"
                ),
                "title": "确认解锁并转存到 115 网盘",
                "message": summary,
                "options": [
                    {"label": "确认解锁并转存", "value": f"confirm:{action_id}"},
                    {"label": "取消操作", "value": f"cancel:{action_id}"},
                ],
            },
        }

    def _ensure_enabled_for_api(self) -> Optional[JSONResponse]:
        """若插件未启用，返回 503 安全错误响应。"""
        if not self._enabled:
            return JSONResponse(
                status_code=503,
                content={"error_category": "plugin_disabled", "message": "OmniHub 助手桥接插件未启用"},
            )
        return None

    async def api_get_action(
        self,
        action_id: str,
        user_id: Annotated[str, Depends(require_authenticated_user)],
    ) -> Any:
        """GET /actions/{action_id}：返回当前用户拥有的动作详情，绝不包含执行链接或凭据。"""
        disabled = self._ensure_enabled_for_api()
        if disabled is not None:
            return disabled
        if not is_valid_action_id(action_id):
            return JSONResponse(
                status_code=404,
                content={"error_category": "action_not_found", "message": "动作不存在或无权访问"},
            )
        try:
            detail = self._ensure_store().get_action_detail(action_id=action_id, owner_user_id=user_id)
            return ActionDetailResponse(**detail)
        except ActionStoreError as err:
            return JSONResponse(status_code=err.status_code, content=err.to_payload())

    async def api_claim_action(
        self,
        action_id: str,
        user_id: Annotated[str, Depends(require_authenticated_user)],
    ) -> Any:
        """POST /actions/{action_id}/claim：原子一次性认领动作，返回执行器所需最小执行参数。"""
        disabled = self._ensure_enabled_for_api()
        if disabled is not None:
            return disabled
        if not is_valid_action_id(action_id):
            return JSONResponse(
                status_code=404,
                content={"error_category": "action_not_found", "message": "动作不存在或无权访问"},
            )
        try:
            claim = self._ensure_store().claim_action(action_id=action_id, owner_user_id=user_id)
            return ActionClaimResponse(**claim)
        except ActionStoreError as err:
            return JSONResponse(status_code=err.status_code, content=err.to_payload())

    async def api_submit_result(
        self,
        action_id: str,
        payload: ActionResultRequest,
        user_id: Annotated[str, Depends(require_authenticated_user)],
    ) -> Any:
        """POST /actions/{action_id}/result：幂等上报终态执行结果。"""
        disabled = self._ensure_enabled_for_api()
        if disabled is not None:
            return disabled
        if not is_valid_action_id(action_id):
            return JSONResponse(
                status_code=404,
                content={"error_category": "action_not_found", "message": "动作不存在或无权访问"},
            )
        raw_payload = payload.model_dump() if hasattr(payload, "model_dump") else dict(payload)
        try:
            result = self._ensure_store().submit_result(
                action_id=action_id,
                owner_user_id=user_id,
                payload=raw_payload,
            )
            return ActionResultResponse(**result)
        except ActionStoreError as err:
            return JSONResponse(status_code=err.status_code, content=err.to_payload())

    async def api_status(
        self,
        user_id: Annotated[str, Depends(require_authenticated_user)],
    ) -> BridgeStatusResponse:
        """GET /status：返回脱敏后的桥接配置与动作计数（绝不回显 Bearer Token）。"""
        del user_id
        cfg = getattr(self, "_config", None) or normalize_config(None)
        stats = self._ensure_store().stats()
        return BridgeStatusResponse(
            enabled=bool(self._enabled),
            dian115_base_url=cfg["dian115_base_url"],
            pansou_base_url=cfg["pansou_base_url"],
            pansou_bearer_configured=bool(cfg.get("pansou_bearer_token")),
            action_ttl_seconds=int(cfg["action_ttl_seconds"]),
            max_candidates=int(cfg["max_candidates"]),
            pending_actions=stats["pending_actions"],
            active_claimed_actions=stats["active_claimed_actions"],
            cached_candidates=stats["cached_candidates"],
        )
