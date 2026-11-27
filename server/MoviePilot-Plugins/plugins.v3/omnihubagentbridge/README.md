# OmniHub 助手桥接 (`OmniHubAgentBridge`)

`OmniHubAgentBridge` 是面向 **MoviePilot V3**（`system_version >= 3.2.0`）的智能助手桥接插件，为内置智能助手提供 **癫影 115 + PanSou** 只读资源检索、跨源去重排序与 **115 解锁转存动作提案** 能力，并向原生客户端（iOS / Android / HarmonyOS）暴露受鉴权保护的动作详情、原子一次性认领、幂等结果回传与脱敏状态接口。

---

## 1. 插件定位与安全边界

本插件只负责**检索候选与托管待确认动作状态机**，严禁在服务端代用户执行 115 解锁或网盘转存：

- **只读检索与不透明标识**：`omnihub_search_resources` 与 `omnihub_prepare_action` 工具以及 `GET .../actions/{action_id}` 仅返回脱敏后的媒体元数据、技术规格、积分成本、推荐理由与不透明 `candidate_id`（`ohcand_...`）/ `action_id`（`ohact_...`），**绝不向大模型、聊天记录、工具输出或日志暴露 `share_url`、提取码（`receive_code`）、离线链接（`offline_urls`）、`claim_token`、Cookie 或 Bearer Token**。
- **服务端不执行转存**：服务端智能助手只能发起搜索与创建 `proposed` 动作提案；115 登录态检查、癫影积分校验、Cloudflare Turnstile 人机验证、资源解锁与 115 网盘转存全部由已登录的**原生客户端**在用户显式确认后执行。
- **凭据最小暴露与单向传输**：
  - `pansou_bearer_token` 在表单中使用密码输入框保存，仅在请求 PanSou 网关时作为 `Authorization: Bearer ...` 请求头发送，**绝不发送给癫影 115 网关**。
  - `get_form()` 默认模型不回显已保存密钥；`GET /status` 仅返回布尔字段 `pansou_bearer_configured`；日志 URL 经 `sanitize_log_url()` 剥离查询参数与内嵌凭据。
- **严格鉴权与跨用户隔离**：所有插件 API 路由均启用 `auth: "bear"`（通过 `require_authenticated_user` 校验宿主 Bearer Token 与用户激活状态），候选缓存与动作记录均绑定 `owner_user_id` 与 `session_id`。非动作归属人访问一律返回与不存在完全一致的 `404 action_not_found`，防止动作存在性探测。
- **数据存储隔离**：候选缓存与动作状态机独立持久化在插件数据目录的 SQLite 数据库 `<plugin_data_path>/omnihub_actions.db`（WAL 模式）中，不读写或修改 MoviePilot 核心 ORM 表。

---

## 2. 在 MoviePilot V3 宿主中的安装与启用

### 方式一：通过插件市场安装

1. 确认宿主版本为 **MoviePilot V3 `>= 3.2.0`**（索引元数据位于 `package.v3.json` 的 `OmniHubAgentBridge` 条目，插件源码位于 `plugins.v3/omnihubagentbridge/`）。
2. 在 MoviePilot V3 插件市场搜索 **OmniHub 助手桥接**（`OmniHubAgentBridge`）并安装。
3. 打开插件配置页，开启 **启用 OmniHub 助手桥接**（`enabled`），按需调整网关地址与有效期后保存。

### 方式二：本地插件仓库联调启用

1. 在 MoviePilot V3 环境配置（如 `app.env`）中将包含本仓库的插件目录加入 `PLUGIN_LOCAL_REPO_PATHS`，开发联调时可同时开启 `PLUGIN_AUTO_RELOAD=true`。
2. 重启或重载宿主插件管理器后，在插件管理界面找到 **OmniHub 助手桥接** 并开启 `enabled`。
3. 确认内置技能 `skills/omnihub-resource-officer/SKILL.md` 已随宿主启动同步至 `<CONFIG_PATH>/agent/skills/`（若在运行期间更新了内置技能，需重启宿主或按技能版本号重新同步）。

> **多实例说明**：主实例 `OmniHubAgentBridge` 注册标准工具名 `omnihub_search_resources` 与 `omnihub_prepare_action`；若通过虚拟分身创建额外实例，`scoped_tool_name()` 会自动追加实例后缀（如 `omnihub_search_resources_<suffix>`）以避免工具名冲突。

---

## 3. 配置项与默认网关地址

插件配置前缀为 `omnihubagentbridge_`，各字段及默认值如下：

| 配置字段 | 类型 | 默认值 | 取值限制与说明 |
| --- | --- | --- | --- |
| `enabled` | `boolean` | `false` | 是否启用插件；关闭时注销 Agent 工具且 API 返回 `503 plugin_disabled` |
| `dian115_base_url` | `string` | `https://mp.215736296.xyz/dian115` | 癫影 115 网关基址；历史内网默认值 `http://192.168.50.81:8924` 会自动迁移为当前默认地址；禁止在 URL 中内嵌账号密码，尾部 `/` 自动裁剪 |
| `pansou_base_url` | `string` | `https://mp.215736296.xyz/pansou` | PanSou 网关基址；历史内网默认值 `http://192.168.50.81:8888` 会自动迁移为当前默认地址；禁止内嵌账号密码 |
| `pansou_bearer_token` | `string` | `""` | 可选，PanSou 网关访问用 Bearer Token（配置页密码框输入，不在状态接口或日志中回显） |
| `action_ttl_seconds` | `integer` | `600` | 候选缓存与 `proposed` 动作的有效期（秒），自动约束在 `60`–`3600` 之间 |
| `max_candidates` | `integer` | `8` | 单次检索返回的最大候选数量，自动约束在 `1`–`20` 之间 |

---

## 4. 智能助手工具发现与工具名

当 `OmniHubAgentBridge.get_state()` 为 `True` 时，插件通过 `get_agent_tools()` 向 MoviePilot V3 宿主 `PluginToolCatalog` / `MoviePilotToolFactory` 注册两个工具，并由宿主自动注入当前请求的 `_user_id` 与 `_session_id` 上下文：

| 工具名 | 用途与行为边界 | 主要参数 | 返回内容 |
| --- | --- | --- | --- |
| `omnihub_search_resources` | **只读聚合检索**：若缺少 `tmdb_id`，依次通过宿主 `MediaChain` 与癫影 `/api/search` 解析 TMDB 身份；并发请求癫影 `/api/media/shares` 与 PanSou `/api/search?kw=...&res=merge`；按 115 分享码 / 磁力 `xt` / 离线链接跨源去重合并（优先免积分或已带链接版本），并按分辨率、中字、HDR、编码、体积、使用次数（`use_count`）与解锁积分（`unlock_cost`）综合排序 | `title`（必填）、`tmdb_id`、`media_type`（`movie`/`tv`）、`season`、`resolution`（`4K`/`1080P`/`720P`）、`subtitle`（`chinese`/`中字`/`true` 等）、`min_size_gb`、`max_size_gb`、`limit`、`explanation` | 有界 JSON（上限 16 KB，超限自动裁剪候选数），含 `media` 与仅带安全展示字段及不透明 `candidate_id` 的 `candidates` |
| `omnihub_prepare_action` | **持久化动作提案**：校验 `candidate_id` 归属与有效期，在插件 SQLite 中创建 `state="proposed"` 的待确认动作（不调用任何解锁或转存端点），并生成交互卡片标记与确认提示 | `candidate_id`（必填，`ohcand_...`）、`operation`（默认且当前仅支持 `unlock_and_transfer`）、`explanation` | `action_id`、`marker`（`[omnihub-action:ohact_...]`）、`summary`、`points_cost`、`expires_at`、`risk`、`ask_user_choice_hint`（含 `confirm:{action_id}` 与 `cancel:{action_id}` 选项） |

---

## 5. 插件直连 API 路由（Detail / Claim / Result / Status）

插件注册的 4 个路由由 MoviePilot V3 宿主统一挂载在 `/api/v1/plugin/OmniHubAgentBridge` 下，均要求携带有效用户 Bearer Token（`auth: "bear"`）：

| 方法与路径 | 对应处理器 | 契约模型 | 行为说明 |
| --- | --- | --- | --- |
| `GET /api/v1/plugin/OmniHubAgentBridge/actions/{action_id}` | `api_get_action` | `ActionDetailResponse`（匹配 `shared/contracts/omnihub-agent-action.schema.json`） | 返回当前用户拥有的动作详情（`state`、`media`、`candidate`、`operation`、`risk`、`expires_at`、`fallback_reason`、`updated_at`）。若 `proposed` 已超 `expires_at` 则自动推进为 `expired`。**不包含分享链接、提取码、离线链接或 Token** |
| `POST /api/v1/plugin/OmniHubAgentBridge/actions/{action_id}/claim` | `api_claim_action` | `ActionClaimResponse`（匹配 `shared/contracts/omnihub-agent-action-claim.schema.json`） | 在 SQLite `BEGIN IMMEDIATE` 事务中执行原子一次性认领（`proposed` → `claimed`），签发一次性 `claim_token`（`ohclm_...`）并递增 `claim_version`，返回原生执行器所需的最小 `execution` 载荷（`share_id`、`resource_id`、`share_kind`、`file_name`、`season`、`share_url`、`receive_code`、`offline_urls`、`expected_unlock_cost`） |
| `POST /api/v1/plugin/OmniHubAgentBridge/actions/{action_id}/result` | `api_submit_result` | `ActionResultResponse`（匹配 `shared/contracts/omnihub-agent-action-result.schema.json`） | 幂等回传执行终态（仅接受 `state` 为 `succeeded` 或 `failed`，且 `success` 必须与之一致）。若请求携带 `claim_token`，使用恒定时间比对（`secrets.compare_digest`）校验；`message` 与 `transferred_directory` 经清洗后持久化并返回 |
| `GET /api/v1/plugin/OmniHubAgentBridge/status` | `api_status` | `BridgeStatusResponse` | 返回脱敏后的插件启用状态、网关地址、`pansou_bearer_configured`、`action_ttl_seconds`、`max_candidates` 以及 `pending_actions` / `active_claimed_actions` / `cached_candidates` 计数 |

常见 HTTP 状态与错误分类（`error_category`）：

- `503 plugin_disabled`：插件未启用。
- `401`：宿主 Bearer Token 无效或用户未激活。
- `404 action_not_found`：`action_id` 格式非法、记录不存在或属于其他用户。
- `409 action_already_claimed` / `action_cancelled` / `action_not_claimed` / `action_already_completed` / `invalid_claim_token`：状态机冲突或认领令牌不匹配。
- `410 action_expired`：动作已过 `expires_at` 有效期。
- `422 invalid_state_transition` / `invalid_result_payload`：提交了非终态或非法结果字段。

---

## 6. 示例自然语言请求

配合内置技能 `omnihub-resource-officer`，用户可直接向智能助手发送如下自然语言请求：

- 「帮我找一下《沙丘 2》4K 带中字的 115 资源，先对比画质、体积和积分再让我确认转存。」
- 「搜索剧集《基地》第 2 季的 1080P 中字资源，优先选免积分或者使用次数高的版本。」
- 「就选第 1 个 4K 杜比视界版本，帮我准备转存到 115 网盘。」
- 「帮我看下刚查到的候选里有没有小于 30 GB 的版本，有的话准备那个动作。」
- “Find 4K Chinese-subtitled cloud resources for Dune: Part Two, compare options by size and points, and prepare a transfer to my 115 drive.”

---

## 7. 客户端如何接收与处理不透明标记 (`[omnihub-action:ohact_...]`)

1. **标记下发与剥离**：
   - `omnihub_prepare_action` 返回 `marker`（形如 `[omnihub-action:ohact_...]`）与 `ask_user_choice_hint`。
   - 助手在回复文本或 `ask_user_choice` 的 `message`/`title` 中原样保留 `[omnihub-action:ohact_...]`，并使用 `confirm:{action_id}` 与 `cancel:{action_id}` 作为按钮选项值。
   - 原生客户端借助共享 Rust 内核（`shared/core-rust/crates/mp-core-model/src/omnihub_agent_action.rs`）及各端原生解析器（如 `OmniHubAgentActionMarker`）严格提取合法的 `ohact_...` ID，并从气泡正文的 Markdown 中无损剥离原始标记字符串，避免向用户展示技术占位符。
2. **渲染原生交互卡片**：
   - 客户端携带当前用户登录态调用 `GET /api/v1/plugin/OmniHubAgentBridge/actions/{action_id}` 拉取权威动作详情，渲染富交互动作卡片（展示媒体信息、规格标签、体积、消耗积分、风险提示、有效期与确认/取消操作）。
3. **确认执行与隐藏技术回执**：
   - 用户在客户端点击确认按钮后，原生执行器先完成前置检查与一次性 `/claim`，执行本地解锁与 115 转存，再向 `POST .../result` 上报终态结果，并通过隐藏技术消息（`echo_user: false`，前缀 `[omnihub-action-result]`）通知智能助手生成面向用户的安全结果摘要。

---

## 8. 115 登录、Turnstile、积分校验与幂等机制

原生客户端协调器（如 `OmniHubAgentActionCoordinator`）围绕 **“前置校验不扣认领、认领后不重入”** 设计：

1. **115 登录前置续接**：
   - 在调用 `/claim` 之前检查本地 115 凭据快照（`pan115HasCookie`）。若尚未登录 115，状态切至 `awaitingPan115Login` 并拉起原生 115 扫码登录弹层（如 `One115QrLoginSheet`），此时**尚未认领动作也未消耗积分**；扫码成功后自动恢复并继续后续校验。
2. **癫影积分前置校验**：
   - 在 `/claim` 之前刷新癫影账户状态并通过 `OmniHubAgentPointsGuard` 核对 `expected_unlock_cost` 与当前可用积分。若积分不足或状态刷新失败，进入 `preconditionBlocked` 并提示原因，**不会消耗一次性认领资格**。
3. **Cloudflare Turnstile 人机验证续接**：
   - 仅在已认领后的癫影解锁阶段触发。若接口返回 `turnstile_required`，客户端保留内存中的 `claim` 与 `claim_token`，切入 `awaitingTurnstile` 并打开原生 Turnstile 验证弹层（如 `Dian115TurnstileVerifySheet`）。验证完成后使用获得的验证令牌或兜底解锁结果直接恢复解锁与转存，**绝不重复调用 `/claim`**。
   - 会话外触发（例如认领上下文已在进程重启后丢失）会安全进入 `ambiguous` 锁定态，避免重复认领和重复扣分。
4. **端到端幂等与异常恢复**：
   - **服务端**：`claim_action` 通过 SQLite 单事务条件更新保证至多成功一次；`submit_result` 对完全一致的终态重放返回幂等成功，对终态翻转（如 `succeeded` 改 `failed`）返回 `409 action_already_completed`。
   - **客户端**：本地持久化执行账本（`OmniHubAgentExecutionLedger`）在每个关键网络步骤前落盘状态，并发集合 `inFlightActionIDs` 与 `!phase.allowsNewClaim` 阻止双击重复触发。若 App 在执行途中被杀或重启：
     - 中断于 `claiming` / `claimed` / `unlocking` / `transferring`：重启后收口为 `ambiguous`，安全锁定并提示用户核实 115 目录，防止二次扣分或重复转存。
     - 中断于 `submittingResult`：重启后收口为 `pendingResultRetry`，点击重试仅补报 `POST .../result`，绝不重新解锁或重新转存。

---

## 9. 故障排查与回滚

### 常见问题排查

| 现象 / 错误 | 常见原因 | 处理建议 |
| --- | --- | --- |
| 助手提示工具不可用或返回 `503 plugin_disabled` | 插件未启用或未在 V3 宿主完成加载 | 检查插件配置 `enabled` 是否开启，调用 `GET /api/v1/plugin/OmniHubAgentBridge/status` 核实运行状态 |
| 搜索返回 `unable_to_resolve_tmdb_id` | 片名过于模糊且宿主 `MediaChain` 与癫影 `/api/search` 均未命中 | 补充更精确片名、年份，或直接指定数字 `tmdb_id` 后重试 |
| 卡片显示 `action_expired`（`410`）或 `candidate_expired` | 超过 `action_ttl_seconds`（默认 600 秒） | 重新让助手检索候选并生成新的待确认动作 |
| 提示 `action_already_claimed`（`409`） | 动作已被认领过或发生跨端并发认领 | 切勿强行重试；先查看 115 目标目录或癫影消费记录，必要时重新搜索发起新动作 |
| 返回 `404 action_not_found` | `action_id` 非法或当前登录用户与动作发起用户不一致 | 确认客户端与助手对话使用的是同一 MoviePilot 登录账号 |
| PanSou 检索异常（HTTP 401/403） | 私有 PanSou 网关需要鉴权但未配置有效 `pansou_bearer_token` | 在插件配置中更新 `pansou_bearer_token` 后重试 |
| 助手未按工作流调用工具或未输出标记 | 内置技能 `omnihub-resource-officer` 尚未同步到运行目录 | 重启 MoviePilot V3 宿主，确认 `<CONFIG_PATH>/agent/skills/omnihub-resource-officer/SKILL.md` 已更新 |

### 安全回滚

- **快速停用**：在 MoviePilot V3 插件配置中关闭 `enabled` 并保存，插件会立即停止向外暴露 `get_agent_tools()`，所有动作 API 将返回 `503 plugin_disabled`。
- **完全移除**：停用并卸载 `OmniHubAgentBridge` 插件后，按需删除插件数据目录下的 `omnihub_actions.db` 即可；本插件未修改 MoviePilot 核心数据库表结构，卸载与清理不影响宿主其他功能。
