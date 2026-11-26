# OmniHub × MoviePilot-App v2 工程决策留档（M0 基线）

本文档对应 [PROJECT_HANDOFF_MAC.md](file:///Users/vias/moviepilot_app/docs/PROJECT_HANDOFF_MAC.md) 第七节所列 6 项关键工程决策的正式拍板结果，以及当前仍待用户补充的外部仓库信息。

## 一、已拍板工程决策（6 项）

### 决策 1：资源搜索页交互形态与最小入口范围
- **影视详情页（「搜索资源」）**：先弹出三渠道选择 Sheet（`PT` / `癫影` / `PanSou`）；用户选择「癫影」或「PanSou」后，**Push 推入全屏页面**。
- **独立 `OmniCloudResourceSearchPage` 入口**：本期仅挂载在 **「更多 → 资源与媒体流转」** 下。
- **本期不新增入口（保持最小钩子面）**：
  - 媒体库详情页（`NativeMediaServerDetailPage`）
  - 探索页（`NativeExplorePage`）长按菜单
  - 全局搜索页（`NativeMediaSearchPage`）
  - 剧集分季卡片快捷入口

### 决策 2：Bundle ID 与多端共存策略
- **沿用官方 Bundle ID**：`com.moviepilot.app`。
- **工程与校验脚本保持上游原样**：不修改 `ios/project.yml` 与 `tools/ios/verify-ipa.py`。
- **共存策略**：接受与官方签名版本安装冲突时不共存；必要时由用户自行卸载官方版本后再安装无签名/自签 IPA。

### 决策 3：跨平台维护与发布范围
- **仅维护 iOS**：本期目标交付为 **iOS 无签名真机 IPA**。
- **Android 与鸿蒙保持上游原样**：`android/` 与 `harmony/` 目录代码不纳入本次功能修改及 CI 改造范围。

### 决策 4：本期功能严格边界
- **本期严格限定范围**：
  1. 癫影 115（Dian115）
  2. PanSou（盘搜）
  3. 115 扫码登录 / Keychain Cookie / 转存（代理 + 直连兜底）
  4. 独立网盘资源搜索页（`OmniCloudResourceSearchPage`）
- **本期不引入功能**：GitHub Actions 构建进度 UI、内部更新日志、豆瓣短评弹幕。

### 决策 5：权限边界、默认服务地址与仓库安全边界
- **权限策略**：无官方 PT `search` 权限的普通成员，**仍允许**看到并使用癫影 / PanSou 网盘搜索。
- **默认服务 Host 与 115 目录 CID**：
  - `dian115Host`：`https://mp.215736296.xyz/dian115`
  - `pansouHost`：`https://mp.215736296.xyz/pansou`
  - `movieCid`：`3374319270869599334`
  - `tvCid`：`3374342216908539463`
- **仓库可见性与远程推送禁令**：
  - 目标远程 fork 仓库按 **Private** 作为暂定安全默认。
  - 当前 `origin` 与 `upstream` 均指向官方上游 `https://github.com/jxxghp/MoviePilot-App.git`。
  - **在用户提供实际 fork URL 前，严禁创建、替换或 `push` `origin`，严禁向 `jxxghp` 官方仓库执行任何推送操作。**

### 决策 6：配置持久化策略
- **第一版仅本地持久化 + 设置页手动修改 Host**。
- 不预留远程 Raw JSON 配置源，不引入外部配置依赖。

---

## 二、未决事项（Pending User Input）

- **实际 `origin` 私有 fork 仓库 URL 尚未提供**：当前仓库 `origin` 暂保持指向 `https://github.com/jxxghp/MoviePilot-App.git`（只读同步用），待用户明确提供个人 Private fork URL 后再执行 `git remote set-url origin <fork-url>` 并推进远程推送。

---

## 三、M0 基线核对记录

- **交接文档核对**：`docs/PROJECT_HANDOFF_MAC.md` 与 `/Users/vias/Downloads/PROJECT_HANDOFF_MAC.md` 字节完全一致（33,076 bytes，SHA-256：`7c0c66af677c1db112cff352b554f15748b79f75b6d6b90d4e20a2ec9228a4d4`）。
- **上游与仓库提交现状**：
  - 上游基线：`jxxghp/MoviePilot-App` `v2` 分支 `a0057255bff2a8093a82f4bbc4b1300b8076f46f`（`v2.0.5-1-ga005725`）
  - M0 初始化提交：`e416726c5a6f5684c827f616a8d8a09e841448d3`
  - M1 候选核心包提交：`7f476d4c2ca146dd4967e1400b13f7d8d400d3c7`（当前状态为 `candidate_pending_supervisor_review`，尚未经过监督官验收）
- **工具链环境**：
  - Xcode：`26.4`（Build `17E192`，`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`）
  - XcodeGen：`2.48.0`
  - Swift：`6.3`（`swiftlang-6.3.0.123.5` / `swift-driver 1.148.6`）
- **核心单测基线验证**：`zsh tools/ios/test-core.sh` 退出码 `0`，XCTest `14/14` 通过，Swift Testing `429/429`（`54` suites）通过，完整日志保存于 `/tmp/moviepilot-m0-final-test.log`。
