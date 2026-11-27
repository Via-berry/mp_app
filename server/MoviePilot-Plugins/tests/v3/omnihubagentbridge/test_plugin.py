"""OmniHubAgentBridge V3 插件单元测试（支持 stdlib unittest 与 pytest 运行）。"""

from __future__ import annotations

import asyncio
import importlib
import importlib.util
import json
import logging
import re
import sys
import tempfile
import threading
import types
import unittest
from pathlib import Path
from typing import Any, Optional

REPO_ROOT = Path(__file__).resolve().parents[3]
PLUGIN_DIR = REPO_ROOT / "plugins.v3" / "omnihubagentbridge"
WORKSPACE_ROOT = REPO_ROOT.parents[1]
CONTRACTS_DIR = WORKSPACE_ROOT / "shared" / "contracts"


def _ensure_host_stubs() -> None:
    """当无宿主依赖（如纯 stdlib unittest 环境）时注册最小等价测试桩。"""
    if "pydantic" not in sys.modules:
        pydantic_mod = types.ModuleType("pydantic")

        class _FieldInfo:
            def __init__(self, default: Any = ..., **kwargs: Any) -> None:
                self.default = default
                self.kwargs = kwargs

        def Field(default: Any = ..., **kwargs: Any) -> Any:
            return _FieldInfo(default=default, **kwargs)

        class BaseModel:
            def __init__(self, **kwargs: Any) -> None:
                annotations = {}
                for cls in reversed(self.__class__.__mro__):
                    annotations.update(getattr(cls, "__annotations__", {}))
                for name in annotations:
                    if name in kwargs:
                        val = kwargs[name]
                    else:
                        attr = getattr(self.__class__, name, ...)
                        if isinstance(attr, _FieldInfo):
                            if attr.default is not ...:
                                val = attr.default
                            elif "default_factory" in attr.kwargs:
                                val = attr.kwargs["default_factory"]()
                            else:
                                raise ValueError(f"Missing required field: {name}")
                        elif attr is not ...:
                            val = attr
                        else:
                            raise ValueError(f"Missing required field: {name}")
                    setattr(self, name, val)

            def model_dump(self) -> dict[str, Any]:
                out: dict[str, Any] = {}
                for key, val in self.__dict__.items():
                    if key.startswith("_"):
                        continue
                    if isinstance(val, BaseModel):
                        out[key] = val.model_dump()
                    elif isinstance(val, list):
                        out[key] = [
                            item.model_dump() if isinstance(item, BaseModel) else item
                            for item in val
                        ]
                    else:
                        out[key] = val
                return out

        pydantic_mod.BaseModel = BaseModel  # type: ignore[attr-defined]
        pydantic_mod.Field = Field  # type: ignore[attr-defined]
        sys.modules["pydantic"] = pydantic_mod

    if "fastapi" not in sys.modules:
        fastapi_mod = types.ModuleType("fastapi")
        fastapi_resp_mod = types.ModuleType("fastapi.responses")

        class HTTPException(Exception):
            def __init__(self, status_code: int, detail: Any = None) -> None:
                super().__init__(str(detail))
                self.status_code = status_code
                self.detail = detail

        def Depends(dependency: Any = None) -> Any:
            return dependency

        class JSONResponse:
            def __init__(self, status_code: int = 200, content: Any = None) -> None:
                self.status_code = status_code
                self.content = content

        fastapi_mod.Depends = Depends  # type: ignore[attr-defined]
        fastapi_mod.HTTPException = HTTPException  # type: ignore[attr-defined]
        fastapi_resp_mod.JSONResponse = JSONResponse  # type: ignore[attr-defined]
        sys.modules["fastapi"] = fastapi_mod
        sys.modules["fastapi.responses"] = fastapi_resp_mod

    if "app" not in sys.modules:
        app_mod = types.ModuleType("app")
        app_mod.__path__ = []  # type: ignore[attr-defined]
        sys.modules["app"] = app_mod

    def _ensure_pkg(name: str) -> types.ModuleType:
        if name not in sys.modules:
            mod = types.ModuleType(name)
            mod.__path__ = []  # type: ignore[attr-defined]
            sys.modules[name] = mod
        return sys.modules[name]

    if "app.sdk.plugin" not in sys.modules:
        _ensure_pkg("app.sdk")
        sdk_plugin = types.ModuleType("app.sdk.plugin")

        class _PluginBase:
            def __init__(self) -> None:
                pass

            def get_data_path(self, plugin_id: Optional[str] = None) -> Path:
                del plugin_id
                return Path(tempfile.gettempdir()) / "omnihubagentbridge_default"

        class PluginManager:
            running_plugins: dict[str, Any] = {}

        sdk_plugin._PluginBase = _PluginBase  # type: ignore[attr-defined]
        sdk_plugin.PluginManager = PluginManager  # type: ignore[attr-defined]
        sys.modules["app.sdk.plugin"] = sdk_plugin

    if "app.sdk.logging" not in sys.modules:
        _ensure_pkg("app.sdk")
        sdk_log = types.ModuleType("app.sdk.logging")
        sdk_log.logger = logging.getLogger("omnihubagentbridge.test")  # type: ignore[attr-defined]
        sys.modules["app.sdk.logging"] = sdk_log

    if "app.sdk.network" not in sys.modules:
        _ensure_pkg("app.sdk")
        sdk_net = types.ModuleType("app.sdk.network")

        class AsyncRequestUtils:
            def __init__(self, **kwargs: Any) -> None:
                self.kwargs = kwargs

            async def request(self, *args: Any, **kwargs: Any) -> Any:
                raise RuntimeError("Real network disabled in unit tests")

        sdk_net.AsyncRequestUtils = AsyncRequestUtils  # type: ignore[attr-defined]
        sys.modules["app.sdk.network"] = sdk_net

    if "app.sdk.security" not in sys.modules:
        _ensure_pkg("app.sdk")
        sdk_sec = types.ModuleType("app.sdk.security")
        sdk_sec.verify_token = lambda: None  # type: ignore[attr-defined]
        sys.modules["app.sdk.security"] = sdk_sec

    if "app.db.oper.user" not in sys.modules:
        _ensure_pkg("app.db")
        _ensure_pkg("app.db.oper")
        user_mod = types.ModuleType("app.db.oper.user")

        class UserOper:
            async def async_get_by_id(self, user_id: int) -> Any:
                return types.SimpleNamespace(id=user_id, is_active=True)

        user_mod.UserOper = UserOper  # type: ignore[attr-defined]
        sys.modules["app.db.oper.user"] = user_mod

    if "app.schemas.token" not in sys.modules:
        _ensure_pkg("app.schemas")
        token_mod = types.ModuleType("app.schemas.token")

        class TokenPayload:
            def __init__(self, sub: Optional[int] = None, **kwargs: Any) -> None:
                self.sub = sub
                for k, v in kwargs.items():
                    setattr(self, k, v)

        token_mod.TokenPayload = TokenPayload  # type: ignore[attr-defined]
        sys.modules["app.schemas.token"] = token_mod

    if "app.schemas.types" not in sys.modules:
        _ensure_pkg("app.schemas")
        types_mod = types.ModuleType("app.schemas.types")

        class MediaType:
            MOVIE = "movie"
            TV = "tv"

        types_mod.MediaType = MediaType  # type: ignore[attr-defined]
        sys.modules["app.schemas.types"] = types_mod

    if "app.chain.media" not in sys.modules:
        _ensure_pkg("app.chain")
        chain_media = types.ModuleType("app.chain.media")

        class MediaChain:
            async def async_search(self, title: str, mtype: Any = None) -> tuple[Any, list[Any]]:
                del title, mtype
                return None, []

        chain_media.MediaChain = MediaChain  # type: ignore[attr-defined]
        sys.modules["app.chain.media"] = chain_media

    if "app.agent.tools.base" not in sys.modules:
        _ensure_pkg("app.agent")
        _ensure_pkg("app.agent.tools")
        base_mod = types.ModuleType("app.agent.tools.base")

        class MoviePilotTool:
            name: str = ""
            description: str = ""
            args_schema: Any = None

            def __init__(self, session_id: str, user_id: str, **kwargs: Any) -> None:
                del kwargs
                self._session_id = session_id
                self._user_id = user_id

        base_mod.MoviePilotTool = MoviePilotTool  # type: ignore[attr-defined]
        sys.modules["app.agent.tools.base"] = base_mod


def _load_plugin_package():
    """通过 app.plugins.omnihubagentbridge 生产命名空间导入插件。"""
    _ensure_host_stubs()
    if "app.plugins" not in sys.modules:
        plugins_pkg = types.ModuleType("app.plugins")
        plugins_pkg.__path__ = [str(REPO_ROOT / "plugins.v3")]  # type: ignore[attr-defined]
        sys.modules["app.plugins"] = plugins_pkg

    pkg_name = "app.plugins.omnihubagentbridge"
    if pkg_name not in sys.modules:
        spec = importlib.util.spec_from_file_location(
            pkg_name,
            PLUGIN_DIR / "__init__.py",
            submodule_search_locations=[str(PLUGIN_DIR)],
        )
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        sys.modules[pkg_name] = module
        spec.loader.exec_module(module)
    return importlib.import_module(pkg_name)


plugin_pkg = _load_plugin_package()
OmniHubAgentBridge = plugin_pkg.OmniHubAgentBridge
normalize_config = plugin_pkg.normalize_config
require_authenticated_user = plugin_pkg.require_authenticated_user
action_store_mod = importlib.import_module("app.plugins.omnihubagentbridge.action_store")
client_mod = importlib.import_module("app.plugins.omnihubagentbridge.omnihub_client")
tools_mod = importlib.import_module("app.plugins.omnihubagentbridge.tools")


class _MockGatewayRouter:
    """离线网关 HTTP 模拟路由，禁止访问任何真实网络。"""

    def __init__(self) -> None:
        self.calls: list[dict[str, Any]] = []
        self.dian115_search_payload: dict[str, Any] = {"results": []}
        self.dian115_shares_payload: dict[str, Any] = {"shares": []}
        self.pansou_payload: dict[str, Any] = {"code": 0, "data": {"total": 0, "merged_by_type": {}}}
        self.oversized_next: bool = False

    async def transport(
        self,
        method: str,
        url: str,
        params: Optional[dict[str, Any]],
        headers: dict[str, str],
        timeout: float,
    ) -> tuple[int, bytes, Optional[int]]:
        self.calls.append({
            "method": method,
            "url": url,
            "params": dict(params or {}),
            "headers": dict(headers),
            "timeout": timeout,
        })
        if self.oversized_next:
            self.oversized_next = False
            huge = b"x" * (client_mod.MAX_RESPONSE_BYTES + 10)
            return 200, huge, len(huge)
        if url.endswith("/api/search") and "dian115" in url:
            body = json.dumps(self.dian115_search_payload).encode("utf-8")
            return 200, body, len(body)
        if url.endswith("/api/media/shares"):
            body = json.dumps(self.dian115_shares_payload).encode("utf-8")
            return 200, body, len(body)
        if url.endswith("/api/search") and "pansou" in url:
            body = json.dumps(self.pansou_payload).encode("utf-8")
            return 200, body, len(body)
        return 404, b'{"error": "not found"}', 22


def _assert_matches_action_schema(payload: dict[str, Any]) -> None:
    """对照 shared/contracts/omnihub-agent-action.schema.json 校验详情响应。"""
    required = {
        "schema_version", "action_id", "state", "media",
        "candidate", "operation", "risk", "expires_at",
    }
    assert required <= set(payload.keys())
    assert payload["schema_version"] == 1
    assert re.fullmatch(r"^ohact_[a-z0-9_]{1,58}$", payload["action_id"])
    assert payload["state"] in {"proposed", "claimed", "executing", "succeeded", "failed", "expired", "cancelled"}
    assert payload["expires_at"] >= 1
    media = payload["media"]
    assert media["tmdb_id"] >= 1
    assert media["media_type"] in {"movie", "tv"}
    assert media["title"].strip()
    cand = payload["candidate"]
    assert cand["source"] in {"dian115", "pansou"}
    assert cand["candidate_id"].strip()
    assert cand["display_title"].strip()
    assert isinstance(cand["has_chinese_subtitle"], bool)
    assert cand["size_bytes"] >= 0
    assert cand["use_count"] >= 0
    assert cand["unlock_cost"] >= 0
    assert cand["recommendation"].strip()
    op = payload["operation"]
    assert op == {"kind": "unlock_and_transfer", "target": "pan115", "directory_kind": media["media_type"]}
    risk = payload["risk"]
    assert isinstance(risk["spends_points"], bool)
    assert isinstance(risk["writes_remote_files"], bool)
    # 详情接口绝不能泄露执行参数或认领令牌
    for forbidden in ("execution", "share_url", "receive_code", "offline_urls", "claim_token", "share_id"):
        assert forbidden not in payload
        assert forbidden not in cand


def _assert_matches_claim_schema(payload: dict[str, Any]) -> None:
    """对照 shared/contracts/omnihub-agent-action-claim.schema.json 校验认领响应。"""
    required = {
        "schema_version", "action_id", "state", "source", "claim_token",
        "claim_version", "expires_at", "media", "operation", "risk", "execution",
    }
    assert required <= set(payload.keys())
    assert payload["schema_version"] == 1
    assert re.fullmatch(r"^ohact_[a-z0-9_]{1,58}$", payload["action_id"])
    assert payload["state"] == "claimed"
    assert payload["source"] in {"dian115", "pansou"}
    assert 8 <= len(payload["claim_token"]) <= 256
    assert not any(ch.isspace() for ch in payload["claim_token"])
    assert payload["claim_version"] >= 1
    execution = payload["execution"]
    assert execution["share_id"].strip()
    assert execution["share_kind"].strip() and not any(ch.isspace() for ch in execution["share_kind"])
    assert execution["expected_unlock_cost"] >= 0
    assert isinstance(execution["offline_urls"], list)
    for url in execution["offline_urls"]:
        assert re.match(r"^(?:magnet:\?|ed2k://|https?://)\S+$", url)


def _assert_matches_result_schema(payload: dict[str, Any]) -> None:
    """对照 shared/contracts/omnihub-agent-action-result.schema.json 校验结果响应。"""
    required = {
        "schema_version", "action_id", "state", "stage", "success",
        "message", "added_count", "already_exists_count",
    }
    assert required <= set(payload.keys())
    assert payload["schema_version"] == 1
    assert re.fullmatch(r"^ohact_[a-z0-9_]{1,58}$", payload["action_id"])
    assert payload["state"] in {"succeeded", "failed"}
    assert (payload["state"] == "succeeded") == payload["success"]
    assert payload["added_count"] >= 0
    assert payload["already_exists_count"] >= 0
    assert "claim_token" not in payload


class OmniHubAgentBridgeTests(unittest.IsolatedAsyncioTestCase):
    """覆盖配置、搜索归并排序、清洗、动作生命周期、隔离与包索引契约。"""

    def setUp(self) -> None:
        self._tmpdir = tempfile.TemporaryDirectory(prefix="omnihub_bridge_test_")
        self.data_dir = Path(self._tmpdir.name)
        self.now = 1_800_000_000
        self.router = _MockGatewayRouter()
        self.plugin = self._make_plugin()

    def tearDown(self) -> None:
        self._tmpdir.cleanup()

    def _make_plugin(self, **overrides: Any) -> Any:
        plugin = object.__new__(OmniHubAgentBridge)
        plugin.get_data_path = lambda plugin_id=None: self.data_dir
        cfg = {
            "enabled": True,
            "dian115_base_url": "https://dian115.example.invalid/",
            "pansou_base_url": "https://pansou.example.invalid/",
            "pansou_bearer_token": "tok_test_synthetic_001",
            "action_ttl_seconds": 600,
            "max_candidates": 8,
        }
        cfg.update(overrides)
        plugin.init_plugin(cfg)
        plugin._store = action_store_mod.ActionStore(
            self.data_dir / "omnihub_actions.db",
            clock=lambda: self.now,
        )
        plugin._gateway_client = client_mod.OmniHubGatewayClient(
            dian115_base_url=plugin._config["dian115_base_url"],
            pansou_base_url=plugin._config["pansou_base_url"],
            pansou_bearer_token=plugin._config["pansou_bearer_token"],
            transport=self.router.transport,
        )
        return plugin

    def test_config_normalization_and_bounds(self) -> None:
        """配置默认值、URL 尾斜杠清洗、TTL 与最大候选数边界应生效。"""
        default_cfg = normalize_config(None)
        self.assertFalse(default_cfg["enabled"])
        self.assertEqual(default_cfg["dian115_base_url"], "https://mp.215736296.xyz/dian115")
        self.assertEqual(default_cfg["pansou_base_url"], "https://mp.215736296.xyz/pansou")
        self.assertEqual(default_cfg["pansou_bearer_token"], "")
        self.assertEqual(default_cfg["action_ttl_seconds"], 600)
        self.assertEqual(default_cfg["max_candidates"], 8)

        bounded = normalize_config({
            "enabled": True,
            "dian115_base_url": "https://gw.example.invalid/dian115///",
            "pansou_base_url": "https://user:pass@bad.example.invalid/pansou",
            "pansou_bearer_token": "  tok_abc  ",
            "action_ttl_seconds": 15,
            "max_candidates": 99,
        })
        self.assertEqual(bounded["dian115_base_url"], "https://gw.example.invalid/dian115")
        self.assertEqual(bounded["pansou_base_url"], "https://mp.215736296.xyz/pansou")
        self.assertEqual(bounded["pansou_bearer_token"], "tok_abc")
        self.assertEqual(bounded["action_ttl_seconds"], 60)
        self.assertEqual(bounded["max_candidates"], 20)

        upper_bounded = normalize_config({"action_ttl_seconds": 99999, "max_candidates": 0})
        self.assertEqual(upper_bounded["action_ttl_seconds"], 3600)
        self.assertEqual(upper_bounded["max_candidates"], 1)

        form, model = self.plugin.get_form()
        self.assertEqual(model["action_ttl_seconds"], 600)
        self.assertEqual(model["pansou_bearer_token"], "")
        self.assertTrue(any(c.get("component") == "VForm" for c in form))

    def test_package_metadata_and_contract_sync(self) -> None:
        """package.v3.json 条目、版本与插件类属性及契约文件存在性应保持一致。"""
        package_path = REPO_ROOT / "package.v3.json"
        data = json.loads(package_path.read_text(encoding="utf-8"))
        self.assertIn("OmniHubAgentBridge", data)
        self.assertIn("SimpleMovieCalendar", data)
        meta = data["OmniHubAgentBridge"]
        self.assertEqual(meta["version"], OmniHubAgentBridge.plugin_version)
        self.assertEqual(meta["version"], "0.1.0")
        self.assertEqual(meta["system_version"], ">=3.2.0")
        self.assertIn("v0.1.0", meta["history"])
        self.assertTrue((PLUGIN_DIR / "__init__.py").is_file())
        self.assertTrue((CONTRACTS_DIR / "omnihub-agent-action.schema.json").is_file())

    async def test_search_normalization_dedupe_ranking_and_redaction(self) -> None:
        """检索应对缺失 tmdb_id 自动解析、去重合并、按质量与成本排序且绝不泄露敏感字段。"""
        self.router.dian115_search_payload = {
            "results": [
                {"tmdb_id": 603, "title": "黑客帝国", "year": "1999", "media_type": "movie"}
            ]
        }
        self.router.dian115_shares_payload = {
            "shares": [
                {
                    "id": "d_low",
                    "resource_id": "res_low",
                    "share_kind": "115",
                    "resolution": "1080P",
                    "video_codec": "H.264",
                    "has_chinese_subtitle": False,
                    "total_size_bytes": 5 * 1024 ** 3,
                    "unlock_cost": 10,
                    "use_count": 5,
                    "file_name": "Matrix.1999.1080p.x264 https://share.example.invalid/s/secret1?pwd=ab12 /Users/vias/secret.mkv",
                    "share_url": "https://share.example.invalid/s/secret1",
                    "receive_code": "ab12",
                },
                {
                    "id": "d_dup",
                    "resource_id": "res_dup",
                    "share_kind": "115",
                    "resolution": "4K",
                    "video_codec": "HEVC",
                    "audio_codec": "TrueHD",
                    "hdr": "DV",
                    "has_chinese_subtitle": True,
                    "total_size_bytes": 40 * 1024 ** 3,
                    "unlock_cost": 15,
                    "use_count": 120,
                    "file_name": "Matrix.1999.2160p.DV.HEVC.中字",
                    "share_url": "https://115.com/s/shareddup01",
                },
            ]
        }
        self.router.pansou_payload = {
            "code": 0,
            "data": {
                "total": 4,
                "merged_by_type": {
                    "115": [
                        {
                            "url": "https://115.com/s/shareddup01?password=z9x8",
                            "note": "【标题】：黑客帝国 1999 4K DV HEVC 中字 40GB",
                            "urls": ["https://pan.example.invalid/ignored"],
                        }
                    ],
                    "quark": [
                        {
                            "url": "https://pan.quark.cn/s/quark001",
                            "note": "黑客帝国 4K",
                        }
                    ],
                    "magnet": [
                        {
                            "url": "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Matrix.4K",
                            "urls": ["https://115.com/s/must_not_enter_offline"],
                            "note": "🎬 黑客帝国 2160p HEVC HDR 中字 30GB",
                        }
                    ],
                },
            },
        }

        tools = tools_mod.build_agent_tools(
            "OmniHubAgentBridge",
            plugin_resolver=lambda: self.plugin,
        )
        search_tool = tools[0](session_id="sess_01", user_id="101")
        raw_json = await search_tool.run(title="黑客帝国\x00\n", media_type="movie", limit=5)
        result = json.loads(raw_json)

        self.assertTrue(result["ok"])
        self.assertEqual(result["media"]["tmdb_id"], 603)
        # quark 被过滤，且 shareddup01 跨渠道去重后合并为 1 条，共 3 条
        self.assertEqual(len(result["candidates"]), 3)

        top = result["candidates"][0]
        self.assertEqual(top["resolution"], "4K")
        self.assertTrue(top["has_chinese_subtitle"])
        # 去重合并后取零积分版本，并保留了高人气与 TrueHD/DV 标签
        self.assertEqual(top["unlock_cost"], 0)
        self.assertEqual(top["use_count"], 120)
        self.assertEqual(top["hdr"], "DV")

        # 验证返回给模型的 JSON 绝不含敏感信息
        for forbidden in (
            "tok_test_synthetic_001",
            "share.example.invalid",
            "115.com/s/",
            "ab12",
            "z9x8",
            "magnet:?xt=",
            "/Users/vias/",
            "must_not_enter_offline",
            "share_url",
            "receive_code",
            "offline_urls",
        ):
            self.assertNotIn(forbidden, raw_json)

        # 验证 Bearer Token 只发给 PanSou，不发给 Dian115
        pansou_calls = [c for c in self.router.calls if "pansou" in c["url"]]
        dian_calls = [c for c in self.router.calls if "dian115" in c["url"]]
        self.assertEqual(pansou_calls[0]["headers"].get("Authorization"), "Bearer tok_test_synthetic_001")
        for call in dian_calls:
            self.assertNotIn("Authorization", call["headers"])

    async def test_action_prepare_detail_claim_and_result_lifecycle(self) -> None:
        """测试提案、详情脱敏、一次性认领、幂等结果上报及越权隔离。"""
        self.router.dian115_shares_payload = {
            "shares": [
                {
                    "id": "share_locked_01",
                    "resource_id": "res_999",
                    "share_kind": "115",
                    "resolution": "4K",
                    "video_codec": "HEVC",
                    "has_chinese_subtitle": True,
                    "total_size_bytes": 25 * 1024 ** 3,
                    "unlock_cost": 12,
                    "use_count": 88,
                    "file_name": "Demo.Movie.2025.2160p.HEVC",
                    "share_url": "https://share.example.invalid/s/demo01",
                    "receive_code": "k9m2",
                }
            ]
        }
        tools = tools_mod.build_agent_tools(
            "OmniHubAgentBridge",
            plugin_resolver=lambda: self.plugin,
        )
        search_tool = tools[0](session_id="sess_a", user_id="10")
        prepare_tool = tools[1](session_id="sess_a", user_id="10")

        search_res = json.loads(await search_tool.run(title="Demo Movie", tmdb_id=9001, media_type="movie"))
        cand_id = search_res["candidates"][0]["candidate_id"]

        prep_raw = await prepare_tool.run(candidate_id=cand_id, operation="unlock_and_transfer")
        prep = json.loads(prep_raw)
        self.assertTrue(prep["ok"])
        action_id = prep["action_id"]
        self.assertEqual(prep["marker"], f"[omnihub-action:{action_id}]")
        self.assertEqual(prep["points_cost"], 12)
        self.assertEqual(prep["expires_at"], self.now + 600)
        self.assertTrue(prep["ask_user_choice_hint"]["recommended"])
        self.assertNotIn("demo01", prep_raw)
        self.assertNotIn("k9m2", prep_raw)
        # 确认 prepare 阶段未调用任何解锁或转存端点
        self.assertFalse(any("unlock" in c["url"] or "transfer" in c["url"] for c in self.router.calls))

        # 其他用户无法准备他人候选，也无法探测他人动作存在性
        other_prepare = tools[1](session_id="sess_b", user_id="20")
        other_prep_res = json.loads(await other_prepare.run(candidate_id=cand_id))
        self.assertFalse(other_prep_res["ok"])
        self.assertEqual(other_prep_res["error"], "candidate_not_found")

        other_detail = await self.plugin.api_get_action(action_id=action_id, user_id="20")
        missing_detail = await self.plugin.api_get_action(action_id="ohact_nonexistent_00", user_id="20")
        self.assertEqual(other_detail.status_code, 404)
        self.assertEqual(other_detail.content, missing_detail.content)
        self.assertEqual(other_detail.content["error_category"], "action_not_found")

        # 拥有者读取详情（严格匹配 schema 且无敏感执行参数）
        detail_model = await self.plugin.api_get_action(action_id=action_id, user_id="10")
        detail = detail_model.model_dump()
        _assert_matches_action_schema(detail)
        self.assertEqual(detail["state"], "proposed")

        # 未认领不能直接提交结果
        premature = await self.plugin.api_submit_result(
            action_id=action_id,
            payload=plugin_pkg.ActionResultRequest(
                action_id=action_id,
                state="succeeded",
                stage="transfer",
                success=True,
                message="提前上报",
                added_count=1,
                already_exists_count=0,
            ),
            user_id="10",
        )
        self.assertEqual(premature.status_code, 409)
        self.assertEqual(premature.content["error_category"], "action_not_claimed")

        # 拥有者一次性认领成功
        claim_model = await self.plugin.api_claim_action(action_id=action_id, user_id="10")
        claim = claim_model.model_dump()
        _assert_matches_claim_schema(claim)
        self.assertEqual(claim["execution"]["share_url"], "https://share.example.invalid/s/demo01")
        self.assertEqual(claim["execution"]["receive_code"], "k9m2")
        self.assertEqual(claim["execution"]["expected_unlock_cost"], 12)

        # 二次认领必须被安全拒绝
        second_claim = await self.plugin.api_claim_action(action_id=action_id, user_id="10")
        self.assertEqual(second_claim.status_code, 409)
        self.assertEqual(second_claim.content["error_category"], "action_already_claimed")

        # 错 claim_token 提交结果被拒绝
        bad_token_res = await self.plugin.api_submit_result(
            action_id=action_id,
            payload=plugin_pkg.ActionResultRequest(
                action_id=action_id,
                state="succeeded",
                stage="transfer",
                success=True,
                message="完成",
                added_count=1,
                already_exists_count=0,
                claim_token="ohclm_wrong_token",
            ),
            user_id="10",
        )
        self.assertEqual(bad_token_res.status_code, 409)
        self.assertEqual(bad_token_res.content["error_category"], "invalid_claim_token")

        # 非终态结果（如 proposed / claimed）被拒绝
        bad_state_res = await self.plugin.api_submit_result(
            action_id=action_id,
            payload=plugin_pkg.ActionResultRequest(
                action_id=action_id,
                state="executing",
                stage="transfer",
                success=True,
                message="运行中",
                added_count=0,
                already_exists_count=0,
            ),
            user_id="10",
        )
        self.assertEqual(bad_state_res.status_code, 422)
        self.assertEqual(bad_state_res.content["error_category"], "invalid_state_transition")

        # 正常提交终态成功结果 + 幂等重放
        ok_req = plugin_pkg.ActionResultRequest(
            action_id=action_id,
            state="succeeded",
            stage="transfer",
            success=True,
            message="已转存 1 个文件",
            added_count=1,
            already_exists_count=0,
            transferred_directory="/电影/Demo Movie",
            claim_token=claim["claim_token"],
        )
        res1 = (await self.plugin.api_submit_result(action_id=action_id, payload=ok_req, user_id="10")).model_dump()
        res2 = (await self.plugin.api_submit_result(action_id=action_id, payload=ok_req, user_id="10")).model_dump()
        _assert_matches_result_schema(res1)
        self.assertEqual(res1, res2)

        # 终态不允许翻转为 failed
        flip_res = await self.plugin.api_submit_result(
            action_id=action_id,
            payload=plugin_pkg.ActionResultRequest(
                action_id=action_id,
                state="failed",
                stage="transfer",
                success=False,
                error_category="transfer_error",
                message="尝试篡改终态",
                added_count=0,
                already_exists_count=0,
            ),
            user_id="10",
        )
        self.assertEqual(flip_res.status_code, 409)
        self.assertEqual(flip_res.content["error_category"], "action_already_completed")

    async def test_ttl_expiry_cleanup_no_resurrection_and_cancellation(self) -> None:
        """过期与取消应返回稳定错误分类，且清理绝不能复活过期动作或过期候选。"""
        self.router.pansou_payload = {
            "code": 0,
            "data": {
                "total": 1,
                "merged_by_type": {
                    "magnet": [
                        {
                            "url": "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=TTL.Test.1080p",
                            "note": "TTL Test 1080P 中字 8GB",
                        }
                    ]
                },
            },
        }
        search_res = await self.plugin.async_search_resources(
            user_id="1",
            session_id="s1",
            title="TTL Test",
            tmdb_id=4242,
            media_type="movie",
        )
        cand_id = search_res["candidates"][0]["candidate_id"]
        act1 = self.plugin.prepare_action(
            user_id="1",
            session_id="s1",
            candidate_id=cand_id,
            operation="unlock_and_transfer",
        )["action_id"]
        act2 = self.plugin.prepare_action(
            user_id="1",
            session_id="s1",
            candidate_id=cand_id,
            operation="unlock_and_transfer",
        )["action_id"]

        # 取消 act2
        self.plugin._store.cancel_action(action_id=act2, owner_user_id="1")
        cancelled_claim = await self.plugin.api_claim_action(action_id=act2, user_id="1")
        self.assertEqual(cancelled_claim.status_code, 409)
        self.assertEqual(cancelled_claim.content["error_category"], "action_cancelled")

        # 推进时间跨过 TTL，执行清理后 act1 不得复活
        self.now += 601
        cleanup_stats = self.plugin._store.cleanup()
        self.assertGreaterEqual(cleanup_stats["expired_actions"], 1)
        self.assertGreaterEqual(cleanup_stats["purged_candidates"], 1)

        expired_detail = (await self.plugin.api_get_action(action_id=act1, user_id="1")).model_dump()
        self.assertEqual(expired_detail["state"], "expired")

        expired_claim = await self.plugin.api_claim_action(action_id=act1, user_id="1")
        self.assertEqual(expired_claim.status_code, 410)
        self.assertEqual(expired_claim.content["error_category"], "action_expired")

        # 过期候选也不能再用于准备新动作
        with self.assertRaises(action_store_mod.ActionValidationError) as ctx:
            self.plugin.prepare_action(
                user_id="1",
                session_id="s1",
                candidate_id=cand_id,
                operation="unlock_and_transfer",
            )
        self.assertEqual(ctx.exception.error_category, "candidate_not_found")

    def test_concurrent_claim_succeeds_exactly_once(self) -> None:
        """多线程并发认领同一动作时仅允许一次成功。"""
        store = self.plugin._store
        assert store is not None
        cand = client_mod.NormalizedCandidate(
            source="pansou",
            candidate_id="ohcand_seed",
            display_title="Concurrent.Movie.4K",
            resolution="4K",
            video_codec="HEVC",
            audio_codec=None,
            hdr="HDR",
            has_chinese_subtitle=True,
            size_bytes=20 * 1024 ** 3,
            use_count=0,
            unlock_cost=0,
            share_id="conc01",
            resource_id=None,
            share_kind="115",
            file_name="Concurrent.Movie.4K",
            season=None,
            share_url="https://115.com/s/conc01",
            receive_code="1234",
            offline_urls=[],
            recommendation="4K HDR HEVC · 含中字 · 免积分",
        )
        saved = store.save_candidates(
            owner_user_id="7",
            session_id="s7",
            media={"tmdb_id": 777, "media_type": "movie", "title": "Concurrent Movie"},
            candidates=[cand],
            ttl_seconds=600,
        )
        action_id = store.prepare_action(
            candidate_id=saved[0]["candidate_id"],
            owner_user_id="7",
            session_id="s7",
            operation="unlock_and_transfer",
            ttl_seconds=600,
        )["action_id"]

        successes: list[dict[str, Any]] = []
        conflicts: list[str] = []
        lock = threading.Lock()
        barrier = threading.Barrier(6)

        def _worker() -> None:
            barrier.wait()
            try:
                res = store.claim_action(action_id=action_id, owner_user_id="7")
                with lock:
                    successes.append(res)
            except action_store_mod.ActionStoreError as err:
                with lock:
                    conflicts.append(err.error_category)

        threads = [threading.Thread(target=_worker) for _ in range(6)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        self.assertEqual(len(successes), 1)
        self.assertEqual(len(conflicts), 5)
        self.assertTrue(all(cat == "action_already_claimed" for cat in conflicts))

    async def test_status_endpoint_and_input_sanitization_and_response_cap(self) -> None:
        """/status 不得泄露 Token；非法输入和超大响应体应被安全拦截。"""
        status = (await self.plugin.api_status(user_id="1")).model_dump()
        self.assertTrue(status["enabled"])
        self.assertTrue(status["pansou_bearer_configured"])
        self.assertNotIn("tok_test_synthetic_001", json.dumps(status))

        routes = self.plugin.get_api()
        self.assertEqual(len(routes), 4)
        self.assertTrue(all(r["auth"] == "bear" for r in routes))

        # 空白或非法参数被拦截
        with self.assertRaises(action_store_mod.ActionValidationError):
            await self.plugin.async_search_resources(
                user_id="1",
                session_id="s1",
                title="\x00   \x1b",
                media_type="movie",
            )
        with self.assertRaises(action_store_mod.ActionValidationError):
            await self.plugin.async_search_resources(
                user_id="1",
                session_id="s1",
                title="Valid",
                media_type="anime",
            )

        # 超大网关响应体被安全截断/拦截
        self.router.oversized_next = True
        with self.assertRaises(client_mod.OmniHubClientError) as err_ctx:
            await self.plugin._gateway_client.fetch_dian115_shares(tmdb_id=100, media_type="movie")
        self.assertEqual(err_ctx.exception.category, "response_too_large")


if __name__ == "__main__":
    unittest.main()
