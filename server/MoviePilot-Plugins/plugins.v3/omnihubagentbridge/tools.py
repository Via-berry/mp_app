"""OmniHubAgentBridge 智能助手工具定义（资源检索与动作提案，绝不暴露敏感凭据或分享链接）。"""

from __future__ import annotations

import json
import re
from typing import Any, Callable, Optional, Type

from pydantic import BaseModel, Field

from app.sdk.logging import logger

from .action_store import ActionStoreError
from .omnihub_client import sanitize_model_text, sanitize_user_query

SEARCH_TOOL_NAME = "omnihub_search_resources"
PREPARE_TOOL_NAME = "omnihub_prepare_action"
MAX_TOOL_OUTPUT_CHARS = 16 * 1024


class OmniHubSearchResourcesInput(BaseModel):
    """检索 OmniHub（癫影115 + PanSou）网盘资源的工具参数。"""

    explanation: Optional[str] = Field(
        default=None,
        description="向用户展示的简短调用原因说明",
    )
    title: str = Field(..., description="影视作品名称（中文或外文标题）")
    tmdb_id: Optional[int] = Field(
        default=None,
        description="可选 TMDB 数字 ID；缺失时将通过系统或癫影检索自动解析",
    )
    media_type: str = Field(
        default="movie",
        description="媒体类型：movie（电影）或 tv（剧集）",
    )
    season: Optional[int] = Field(
        default=None,
        description="可选剧集季数（从 0 或 1 开始）",
    )
    resolution: Optional[str] = Field(
        default=None,
        description="可选分辨率筛选：4K、1080P、720P",
    )
    subtitle: Optional[str] = Field(
        default=None,
        description="可选字幕筛选：传入 chinese / 中字 / true 仅保留含中文字幕候选",
    )
    min_size_gb: Optional[float] = Field(
        default=None,
        description="可选最小文件体积（单位 GB）",
    )
    max_size_gb: Optional[float] = Field(
        default=None,
        description="可选最大文件体积（单位 GB）",
    )
    limit: Optional[int] = Field(
        default=None,
        description="可选返回候选数量上限（受插件配置 max_candidates 限制）",
    )


class OmniHubPrepareActionInput(BaseModel):
    """创建待确认 115 解锁转存动作的工具参数。"""

    explanation: Optional[str] = Field(
        default=None,
        description="向用户展示的简短调用原因说明",
    )
    candidate_id: str = Field(
        ...,
        description="由 omnihub_search_resources 返回的不透明 candidate_id",
    )
    operation: str = Field(
        default="unlock_and_transfer",
        description="拟执行的操作类型，当前仅支持 unlock_and_transfer",
    )


def scoped_tool_name(base_name: str, plugin_id: str) -> str:
    """主插件使用标准工具名，虚拟分身追加实例后缀防止重名冲突。"""
    if plugin_id == "OmniHubAgentBridge":
        return base_name
    suffix = re.sub(r"[^a-z0-9_]", "_", plugin_id.lower()).strip("_")
    return f"{base_name}_{suffix}" if suffix else base_name


def _bound_json(payload: dict[str, Any]) -> str:
    """将工具响应序列化为有界 JSON 字符串；超限时自动裁剪候选条数。"""
    text = json.dumps(payload, ensure_ascii=False)
    if len(text) <= MAX_TOOL_OUTPUT_CHARS:
        return text
    if isinstance(payload.get("candidates"), list):
        trimmed = dict(payload)
        items = list(payload["candidates"])
        while items and len(text) > MAX_TOOL_OUTPUT_CHARS:
            items.pop()
            trimmed["candidates"] = items
            trimmed["truncated"] = True
            text = json.dumps(trimmed, ensure_ascii=False)
    if len(text) <= MAX_TOOL_OUTPUT_CHARS:
        return text
    return json.dumps(
        {
            "ok": False,
            "error": "output_too_large",
            "message": "返回结果体积过大，请缩小 limit 或增加筛选条件后重试。",
        },
        ensure_ascii=False,
    )


def _resolve_plugin(plugin_id: str, resolver: Optional[Callable[[], Any]]) -> Any:
    """获取当前运行中的插件实例。"""
    if resolver is not None:
        return resolver()
    from app.sdk.plugin import PluginManager

    return PluginManager().running_plugins.get(plugin_id)


def build_agent_tools(
    plugin_id: str,
    *,
    plugin_resolver: Optional[Callable[[], Any]] = None,
) -> list[Type[Any]]:
    """为指定插件实例构造检索与动作准备两个 Agent 工具类。"""
    from app.agent.tools.base import MoviePilotTool

    search_name = scoped_tool_name(SEARCH_TOOL_NAME, plugin_id)
    prepare_name = scoped_tool_name(PREPARE_TOOL_NAME, plugin_id)

    class OmniHubSearchResourcesTool(MoviePilotTool):
        """聚合查询癫影115 与 PanSou 候选资源（只读检索，不返回任何敏感链接或凭据）。"""

        name: str = search_name
        description: str = (
            "Search cloud media resources from Dian115 and PanSou for movies or TV seasons, "
            "returning ranked, deduplicated candidates with safe metadata (resolution, codecs, HDR, "
            "Chinese subtitle, size, use count, unlock cost) and opaque candidate_id values. "
            "Read-only: never unlocks or transfers files, and never exposes share URLs or codes. "
            "Use omnihub_prepare_action after the user chooses or confirms a candidate."
        )
        args_schema: Type[BaseModel] = OmniHubSearchResourcesInput

        def get_tool_message(self, **kwargs: Any) -> Optional[str]:
            """生成友好的搜索进度提示。"""
            title = sanitize_user_query(kwargs.get("title"), max_len=60)
            return f"正在检索 OmniHub 网盘资源：{title}" if title else "正在检索 OmniHub 网盘资源"

        async def run(
            self,
            title: str,
            tmdb_id: Optional[int] = None,
            media_type: str = "movie",
            season: Optional[int] = None,
            resolution: Optional[str] = None,
            subtitle: Optional[str] = None,
            min_size_gb: Optional[float] = None,
            max_size_gb: Optional[float] = None,
            limit: Optional[int] = None,
            **kwargs: Any,
        ) -> str:
            """执行资源检索、标准化、去重与排序，返回有界安全 JSON。"""
            del kwargs
            plugin = _resolve_plugin(plugin_id, plugin_resolver)
            if plugin is None or not plugin.get_state():
                return _bound_json({
                    "ok": False,
                    "error": "plugin_disabled",
                    "message": "OmniHubAgentBridge 插件未启用或未运行。",
                })
            try:
                result = await plugin.async_search_resources(
                    user_id=str(getattr(self, "_user_id", "") or ""),
                    session_id=str(getattr(self, "_session_id", "") or ""),
                    title=title,
                    tmdb_id=tmdb_id,
                    media_type=media_type,
                    season=season,
                    resolution=resolution,
                    subtitle=subtitle,
                    min_size_gb=min_size_gb,
                    max_size_gb=max_size_gb,
                    limit=limit,
                )
                return _bound_json(result)
            except ActionStoreError as err:
                return _bound_json({
                    "ok": False,
                    "error": err.error_category,
                    "message": sanitize_model_text(err.message, max_len=256),
                })
            except Exception as err:  # noqa: BLE001
                logger.warning(f"OmniHub 搜索工具执行异常（{type(err).__name__}）")
                return _bound_json({
                    "ok": False,
                    "error": "search_failed",
                    "message": "资源检索失败，请稍后重试或检查网关配置。",
                })

    class OmniHubPrepareActionTool(MoviePilotTool):
        """基于已选 candidate_id 生成持久化待确认动作卡片标记，不直接执行解锁或转存。"""

        name: str = prepare_name
        description: str = (
            "Prepare a persisted pending OmniHub unlock-and-transfer action for a chosen candidate_id "
            "from omnihub_search_resources. Returns action_id, marker [omnihub-action:ohact_...], "
            "safe summary, points cost, expiry, and ask_user_choice_hint. "
            "Never executes unlock or transfer on the server; include the exact marker in the reply "
            "or ask the user to confirm."
        )
        args_schema: Type[BaseModel] = OmniHubPrepareActionInput

        def get_tool_message(self, **kwargs: Any) -> Optional[str]:
            """生成友好的动作准备提示。"""
            del kwargs
            return "正在生成 115 转存确认动作"

        async def run(
            self,
            candidate_id: str,
            operation: str = "unlock_and_transfer",
            **kwargs: Any,
        ) -> str:
            """创建归属当前用户与会话的待确认动作，返回安全 JSON。"""
            del kwargs
            plugin = _resolve_plugin(plugin_id, plugin_resolver)
            if plugin is None or not plugin.get_state():
                return _bound_json({
                    "ok": False,
                    "error": "plugin_disabled",
                    "message": "OmniHubAgentBridge 插件未启用或未运行。",
                })
            try:
                result = plugin.prepare_action(
                    user_id=str(getattr(self, "_user_id", "") or ""),
                    session_id=str(getattr(self, "_session_id", "") or ""),
                    candidate_id=candidate_id,
                    operation=operation,
                )
                return _bound_json(result)
            except ActionStoreError as err:
                return _bound_json({
                    "ok": False,
                    "error": err.error_category,
                    "message": sanitize_model_text(err.message, max_len=256),
                })
            except Exception as err:  # noqa: BLE001
                logger.warning(f"OmniHub 动作准备工具执行异常（{type(err).__name__}）")
                return _bound_json({
                    "ok": False,
                    "error": "prepare_failed",
                    "message": "动作准备失败，请检查参数后重试。",
                })

    return [OmniHubSearchResourcesTool, OmniHubPrepareActionTool]
