"""OmniHubAgentBridge 技能、文档与交互契约离线测试（支持 stdlib unittest 与 pytest）。"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[3]
WORKSPACE_ROOT = REPO_ROOT.parents[1]

PLUGIN_DIR = REPO_ROOT / "plugins.v3" / "omnihubagentbridge"
README_PATH = PLUGIN_DIR / "README.md"
SKILL_DIR = WORKSPACE_ROOT / "server" / "MoviePilot" / "skills" / "omnihub-resource-officer"
SKILL_PATH = SKILL_DIR / "SKILL.md"
CONTRACTS_DIR = WORKSPACE_ROOT / "shared" / "contracts"
FIXTURE_PATH = Path(__file__).resolve().parent / "fixtures" / "skill_contract_samples.json"

ACTION_ID_RE = re.compile(r"^ohact_[a-z0-9_]{1,58}$")
FRONTMATTER_RE = re.compile(r"^---\s*\n(.*?)\n---\s*\n(.*)$", re.DOTALL)

# 禁止在文档、技能或测试夹具中出现任何疑似真实凭据或真实分享链接的正则
FORBIDDEN_SECRET_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("real_115_share_url", re.compile(r"https?://(?:[\w.-]+\.)?(?:115\.com|115cdn\.com|anxia\.com)/s/[A-Za-z0-9]+", re.IGNORECASE)),
    ("real_other_pan_share_url", re.compile(r"https?://(?:pan\.quark\.cn|www\.alipan\.com|www\.aliyundrive\.com|pan\.baidu\.com)/s/[A-Za-z0-9]+", re.IGNORECASE)),
    ("real_magnet_link", re.compile(r"magnet:\?xt=urn:btih:[0-9a-fA-F]{40}", re.IGNORECASE)),
    ("real_ed2k_link", re.compile(r"ed2k://\|file\|", re.IGNORECASE)),
    ("bearer_secret_literal", re.compile(r"Bearer\s+(?:sk-|ghp_|gho_|github_pat_|eyJ)[A-Za-z0-9._-]+")),
    ("api_key_literal", re.compile(r"\b(?:sk-[A-Za-z0-9]{16,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b")),
    ("cookie_kv_literal", re.compile(r"\b(?:UID|CID|SEID|KID)=[A-Za-z0-9_-]{8,}")),
    ("inline_credential_kv", re.compile(r"(?i)\b(?:cookie|password|receive_code|code_pwd|pansou_bearer_token)\s*[:=]\s*['\"]?[A-Za-z0-9._-]{4,}['\"]?")),
)


def _parse_frontmatter(content: str) -> tuple[dict[str, Any], str]:
    """解析 SKILL.md 的 YAML 前言与正文（优先使用 PyYAML，缺失时回退确定性解析）。"""
    match = FRONTMATTER_RE.match(content)
    if not match:
        raise AssertionError("SKILL.md missing valid YAML frontmatter delimited by ---")
    raw_yaml, body = match.group(1), match.group(2)

    try:
        import yaml  # type: ignore

        parsed = yaml.safe_load(raw_yaml)
        if not isinstance(parsed, dict):
            raise AssertionError("SKILL.md frontmatter must be a mapping")
        return parsed, body
    except ImportError:
        data: dict[str, Any] = {}
        current_key: str | None = None
        folded_lines: list[str] = []
        for line in raw_yaml.splitlines():
            if current_key is not None:
                if line.startswith(" ") or line.startswith("\t") or not line.strip():
                    if line.strip():
                        folded_lines.append(line.strip())
                    continue
                data[current_key] = " ".join(folded_lines).strip()
                current_key = None
                folded_lines = []
            if ":" not in line:
                continue
            key, val = line.split(":", 1)
            key = key.strip()
            val = val.strip()
            if val in {">-", "|", ">", "|-"}:
                current_key = key
                folded_lines = []
            elif val.isdigit():
                data[key] = int(val)
            else:
                data[key] = val.strip("'\"")
        if current_key is not None:
            data[current_key] = " ".join(folded_lines).strip()
        return data, body


class OmniHubSkillAndReadmeContractTests(unittest.TestCase):
    """验证 bundled skill、插件 README 与合成夹具均满足交互与安全契约。"""

    def test_bundled_skill_exists_and_frontmatter_is_valid(self) -> None:
        """SKILL.md 存在且前言字段满足 MoviePilot 技能加载器规范。"""
        self.assertTrue(SKILL_PATH.is_file(), f"Missing bundled skill: {SKILL_PATH}")
        content = SKILL_PATH.read_text(encoding="utf-8")
        meta, body = _parse_frontmatter(content)

        self.assertEqual(meta.get("name"), SKILL_DIR.name)
        self.assertIsInstance(meta.get("version"), int)
        self.assertGreaterEqual(int(meta["version"]), 1)

        desc = str(meta.get("description") or "").strip()
        self.assertTrue(desc)
        self.assertLessEqual(len(desc), 1024)
        for trigger_word in ("find", "compare", "unlock", "transfer"):
            self.assertIn(trigger_word, desc.lower())

        allowed_raw = str(meta.get("allowed-tools") or "")
        allowed_tools = {tok.strip(",") for tok in allowed_raw.split() if tok.strip(",")}
        self.assertTrue(
            {"omnihub_search_resources", "omnihub_prepare_action", "ask_user_choice"}.issubset(
                allowed_tools
            )
        )
        self.assertTrue(body.strip())

    def test_bundled_skill_workflow_marker_confirm_and_security_rules(self) -> None:
        """SKILL.md 正文必须涵盖检索前置、五维对比、单次提案、原样标记、按钮确认与安全禁忌。"""
        content = SKILL_PATH.read_text(encoding="utf-8")
        lower = content.lower()

        required_phrases = (
            "omnihub_search_resources",
            "omnihub_prepare_action",
            "ask_user_choice",
            "[omnihub-action:ohact_...]",
            "confirm:<action_id>",
            "cancel:<action_id>",
            "unlock_and_transfer",
            "exactly once",
            "resolution",
            "has_chinese_subtitle",
            "size_human",
            "use_count",
            "unlock_cost",
            "cookie",
            "bearer token",
            "share url",
            "receive_code",
            "plugin_disabled",
            "omnihubagentbridge",
            "[omnihub-action-result]",
            "echo_user: false",
        )
        for phrase in required_phrases:
            self.assertIn(phrase, lower, f"SKILL.md missing required contract rule: {phrase}")

        # 严禁出现真实凭据、真实分享链接或明显凭据占位符
        for label, pattern in FORBIDDEN_SECRET_PATTERNS:
            self.assertIsNone(
                pattern.search(content),
                f"SKILL.md matched forbidden secret/url pattern ({label})",
            )

    def test_plugin_readme_covers_install_config_tools_routes_and_resilience(self) -> None:
        """插件 README 必须完整覆盖安装、配置、工具发现、API 路由、标记流转、115/Turnstile/幂等与回滚。"""
        self.assertTrue(README_PATH.is_file(), f"Missing plugin README: {README_PATH}")
        readme = README_PATH.read_text(encoding="utf-8")

        required_tokens = (
            "OmniHubAgentBridge",
            "package.v3.json",
            "PLUGIN_LOCAL_REPO_PATHS",
            "enabled",
            "dian115_base_url",
            "pansou_base_url",
            "pansou_bearer_token",
            "action_ttl_seconds",
            "max_candidates",
            "https://mp.215736296.xyz/dian115",
            "https://mp.215736296.xyz/pansou",
            "get_agent_tools",
            "omnihub_search_resources",
            "omnihub_prepare_action",
            "ask_user_choice",
            "/api/v1/plugin/OmniHubAgentBridge/actions/{action_id}",
            "/api/v1/plugin/OmniHubAgentBridge/actions/{action_id}/claim",
            "/api/v1/plugin/OmniHubAgentBridge/actions/{action_id}/result",
            "/api/v1/plugin/OmniHubAgentBridge/status",
            "[omnihub-action:ohact_...]",
            "confirm:{action_id}",
            "cancel:{action_id}",
            "echo_user: false",
            "Turnstile",
            "115",
            "Cookie",
            "Bearer Token",
            "omnihub_actions.db",
        )
        for token in required_tokens:
            self.assertIn(token, readme, f"README.md missing required content: {token}")

        for label, pattern in FORBIDDEN_SECRET_PATTERNS:
            self.assertIsNone(
                pattern.search(readme),
                f"README.md matched forbidden secret/url pattern ({label})",
            )

    def test_synthetic_fixtures_match_contracts_and_stay_sanitized(self) -> None:
        """合成夹具应符合共享契约字段要求且不含真实 URL 或敏感凭据。"""
        self.assertTrue(FIXTURE_PATH.is_file(), f"Missing fixture file: {FIXTURE_PATH}")
        raw_fixture = FIXTURE_PATH.read_text(encoding="utf-8")
        for label, pattern in FORBIDDEN_SECRET_PATTERNS:
            self.assertIsNone(
                pattern.search(raw_fixture),
                f"Fixture matched forbidden secret/url pattern ({label})",
            )

        data = json.loads(raw_fixture)
        search_res = data["search_response"]
        self.assertTrue(search_res["ok"])
        self.assertGreaterEqual(len(search_res["candidates"]), 1)
        for cand in search_res["candidates"]:
            self.assertTrue(str(cand["candidate_id"]).startswith("ohcand_"))
            for forbidden_key in ("share_url", "receive_code", "offline_urls", "claim_token"):
                self.assertNotIn(forbidden_key, cand)

        prep = data["prepare_response"]
        action_id = prep["action_id"]
        self.assertRegex(action_id, ACTION_ID_RE)
        self.assertEqual(prep["marker"], f"[omnihub-action:{action_id}]")
        hint_values = [opt["value"] for opt in prep["ask_user_choice_hint"]["options"]]
        self.assertEqual(hint_values, [f"confirm:{action_id}", f"cancel:{action_id}"])

        detail = data["action_detail"]
        action_schema = json.loads(
            (CONTRACTS_DIR / "omnihub-agent-action.schema.json").read_text(encoding="utf-8")
        )
        for req_key in action_schema["required"]:
            self.assertIn(req_key, detail)
        self.assertEqual(detail["schema_version"], 1)
        self.assertEqual(detail["action_id"], action_id)
        for forbidden_key in ("share_url", "receive_code", "offline_urls", "claim_token"):
            self.assertNotIn(forbidden_key, json.dumps(detail, ensure_ascii=False))

        claim = data["action_claim"]
        claim_schema = json.loads(
            (CONTRACTS_DIR / "omnihub-agent-action-claim.schema.json").read_text(encoding="utf-8")
        )
        for req_key in claim_schema["required"]:
            self.assertIn(req_key, claim)
        self.assertTrue(claim["execution"]["share_url"].endswith("synthetic01"))
        self.assertIn(".example.invalid", claim["execution"]["share_url"])

        result_schema = json.loads(
            (CONTRACTS_DIR / "omnihub-agent-action-result.schema.json").read_text(encoding="utf-8")
        )
        for result_key in ("action_result_success", "action_result_failure"):
            payload = data[result_key]
            for req_key in result_schema["required"]:
                self.assertIn(req_key, payload)
            self.assertEqual(payload["action_id"], action_id)


if __name__ == "__main__":
    unittest.main()
