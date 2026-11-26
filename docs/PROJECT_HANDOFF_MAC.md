# MoviePilot-App v2 × OmniHub（癫影 115 / PanSou / 115 转存）交接与协同执行规范（macOS 版）

> **给 Mac 端 Codex & Antigravity 的使用说明**：  
> 本文档汇总了本项目在前序架构设计、接口核对、MoviePilot 插件边界论证、以及双 Agent（**Antigravity 主执行 + Codex 只读监督验收**）无人监管闭环中的全部共识与技术规范。  
> 文档已设计为**跨平台自包含**：Mac 端没有原 Windows 下的 `OmniHub` 本地路径也能按本文档完整落地；**动工编码前，请先阅读第七节，向用户一次性确认尚未拍板的 6 项关键决策，然后再从 M0 开始推进。**

---

## 一、项目总目标与三条硬性约束

### 1.1 目标定位
基于官方 [jxxghp/MoviePilot-App](https://github.com/jxxghp/MoviePilot-App/tree/v2) 的 **`v2` 分支（当前参考基线 `2.0.3`，纯原生 SwiftUI + Rust 核心）** 构建新的 iOS 客户端，移植原 Flutter 版 `OmniHub` 中的网盘搜与转存体系，包括：
1. **癫影 115（Dian115）**：影视匹配检索、分享候选列表、积分解锁、账号状态与签到、隔离 `WKWebView` 授权续期、Cloudflare Turnstile 人机验证。
2. **PanSou（盘搜）**：多渠道网盘与离线资源聚合搜索、115 分享免登快照测容、离线协议优先防误判解析。
3. **115 网盘凭证与转存体系**：原生二维码扫码登录（4 设备身份）、Keychain Cookie 持久化、凭证状态探针、网关代理转存 + 115 直连兜底、磁力/电驴/直链防污染校验。
4. **独立原生「网盘资源搜索页」（`OmniCloudResourceSearchPage`）** 及影视详情/媒体库/探索页/设置页的无侵入融合入口。

### 1.2 不可突破的三条红线
1. **后端接口 100% 复用**：完全沿用现有 `omnihubapi`（癫影网关）、`pansou` 与 115 网盘现有接口路径、参数、Header、请求体及容错逻辑，**不新增、不修改任何后端接口**，保证原 Flutter 版 `OmniHub` 继续正常使用。
2. **极低耦合与高可复用**：上游 `MoviePilot-App` 仍在高频更新，新增代码必须严格采用「**独立本地 Swift Package + 独立原生 UI 目录 + 设计桥接层 + 最小单行钩子**」结构，确保随时可执行 `git merge upstream/v2` 且仅需在极少数约定锚点解决微小接入点。
3. **Mac 本地编译器真实验收 + 双 Agent 严格分工**：Mac 环境具备完整 Xcode 与 SwiftPM 工具链，**所有里程碑均须跑过真实 Swift 单测与 Xcode 构建门禁**；**Antigravity 负责写码与构建，Codex 仅以只读方式监督验收与下达下一步指令**，禁止双 Agent 同时写盘。

---

## 二、上游基线画像（MoviePilot-App v2）

> 说明：以下路径与参数均基于 `jxxghp/MoviePilot-App` `v2` 分支（参考版本 `2.0.3`）实测整理，初始化仓库后可再次核对行号。

### 2.1 工程结构与本地编译脚本
* **工程配置（`ios/project.yml` & `ios/Package.swift`）**：
  * XcodeGen（`minimumXcodeGenVersion: 2.46.0`），`SWIFT_VERSION: "6.0"`，严格 Swift 6 并发（`swiftLanguageModes: [.v6]`）。
  * 主 App Target `MoviePilot` 最低部署目标 **iOS 16.0**，默认 `PRODUCT_BUNDLE_IDENTIFIER: com.moviepilot.app`；依赖外部包 `VLCKit` 及内嵌扩展 `MoviePilotWidgets`（iOS 17.0，`group.org.moviepilot.widgets`）。
  * 内部 SPM（`ios/Package.swift`）包含：`MoviePilotCore`、`MoviePilotAPI`、`MoviePilotSession`、`MoviePilotPluginUI`、`MoviePilotPluginForms`。
* **Mac 本地自带编译与验证脚本**（比原 Windows 依赖 GitHub Runner 高效得多）：
  * 核心协议单测：`zsh tools/ios/test-core.sh`
  * 无签名真机 IPA 打包：`bash tools/ios/build-ipa.sh <VERSION> [OUTPUT_DIRECTORY]`（内置 `xcodebuild archive -destination 'generic/platform=iOS' -sdk iphoneos CODE_SIGNING_ALLOWED=NO`）
  * 产物严苛校验：`python3 tools/ios/verify-ipa.py <IPA_PATH> --version <VERSION> --build-number <BUILD_NUMBER>`  
    > **注意**：官方 `verify-ipa.py` 硬编码校验 `CFBundleIdentifier == "com.moviepilot.app"`、`WIDGET_GROUP == "group.org.moviepilot.widgets"`、`DTPlatformName == "iphoneos"`、arm64 真机 Mach-O、无 `embedded.mobileprovision` 及 `MoviePilotAPNsEnvironment == "production"`。若用户在第七节选择修改 Bundle ID，需同步调整验证脚本。

### 2.2 现有搜索入口与安全隔离边界
* 主壳层 `ios/MoviePilot/NativeV2/NativeV2MainShell.swift` 使用 `4+1` 架构与 `NativeWorkspaceDestination`（枚举位于 ~`L2733`，路由分发位于 ~`L1301`）。
* 搜索相关入口现状：
  * 影视详情页 `ios/MoviePilot/NativeV2/Pages/NativeMediaDetailPage.swift`（`actionBar` ~`L674-L688`）直接推入 PT 站点资源页 `NativeResourceSearchPage`；`MediaDetailPayload` 已携带 `tmdbID`、`mediaSource`、`mediaID`、`type`、`title`。
  * 媒体库详情页 `NativeMediaServerDetailPage.swift`（`resourceSearchDestination` ~`L828-L847`）与探索页长按菜单 `NativeExplorePage.swift`（~`L474-L480`）同样直连 `NativeResourceSearchPage`。
  * 全局搜索页 `NativeMediaSearchPage.swift` 当前覆盖影视/媒体库/人物/音乐/合集，不含外部网盘渠道。
  * 更多枢纽页 `NativeMoreHubPage.swift`（`visibleSections`「资源与媒体流转」~`L134`）聚合站点资源/下载/文件/整理历史。
* **网络与凭证隔离红线**：
  * `Info.plist` 已开启 ATS（支持局域网 NAS IP 与公网 HTTPS 反代）并声明局域网权限。
  * MoviePilot 令牌保存于独立 Keychain（`TokenStore.swift`）。**115 Cookie 必须独立 Keychain 存储，癫影 / PanSou / 115 请求必须使用独立 `URLSession(configuration: .ephemeral)`，Turnstile 与授权登录必须使用独立 `WKWebsiteDataStore`，严禁与 MoviePilot 主会话混用凭证或 Cookie。**

---

## 三、架构决策留档：为何不用 MoviePilot 插件替代？

在前期方案讨论中，已明确排除了“用 MoviePilot 后端插件实现癫影 Cookie 续期与 Cloudflare Turnstile 解锁”的路线，原因如下（后续禁止开倒车改走纯插件方案）：

1. **`HttpOnly` Cookie 跨端与同源隔离**：`m.dian115.com` 登录后关键鉴权 Cookie 含 `HttpOnly`，网页 JS 无法完整读取，必须由客户端原生 `WKWebsiteDataStore.httpCookieStore` 穿透采集完整 `cookies[]` 再回传给 `/api/auth/session`。MoviePilot `NativePluginDataPageView.swift` 的 `render_mode == "vue"` 模式仅在免登非持久化 `WKWebView` 中打开**用户自部署 MP 同源前端**，无法跨越到 `m.dian115.com` 域捕获或注入 Cookie。
2. **Turnstile 域绑定与组件能力边界**：`shared/contracts/plugin-ui-schema.json` 与 `PluginComponentCatalog.swift` 明确将 `script / style / iframe / webview` 归入 `.web` 兼容边界，动态表单与 JSON UI 无法安全渲染绑定 `m.dian115.com` 域名的 Cloudflare Turnstile 组件并驱动真实触控验证。
3. **端侧桥接与 115 安全原则**：授权与解锁弹窗依赖原生 `WKScriptMessageHandler` 即时拦截 Token；且 115 个人网盘 Cookie、扫码登录轮询及直连转存兜底属于终端个人网盘操作，不应交由 MoviePilot 主服务后端集中接管。
4. **入口融合要求**：影视详情页、媒体库详情页、全局搜与独立搜索页需要统一原生交互体验与局部弹窗，插件页面无法直接改造官方原生详情页操作栏。

---

## 四、后端接口 100% 复用与核心算法规范

> 以下规范直接整理自原 OmniHub 源码与 `dian115_bridge_api.md`，**严禁擅自更改路径、参数名、JSON 字段名、Cookie 提取逻辑或校验规则**。

### 4.1 癫影网关客户端（`Dian115Client`）
* **默认 Host**：`https://mp.215736296.xyz/dian115`（若存在历史默认值 `http://192.168.50.81:8924` 自动迁移至公网 HTTPS；支持设置页自定义覆盖；若设为公网明文 `http://` 且非内网 IP `192.168./10./172.16-31./localhost/127.0.0.1`，需展示安全提醒）。
* **默认请求头**：`Accept: application/json`，`User-Agent: OmnihubMobile/1.0`。

| 能力 | 方法与路径 | 参数 / 请求体 | 复用规则与容错要求 |
|---|---|---|---|
| 健康检查 | `GET /health` | 无 | 校验 `status == "healthy"` / `initialized` |
| 状态与积分 | `GET /api/status` | 无 | 解析 `service`（默认/离线 fallback）、`is_authenticated`、`points`（回退读 `account.points`）、`is_vip`（回退读 `account.vip`）、`account`（`nickname`、`last_signin_date`、`consecutive_signin`）、`proxy`；按当日 `YYYY-MM-DD` 前缀判定 `isTodaySigned` |
| 影视检索 | `GET /api/search` | `q`, `page`（默认 1） | 返回 `query`、`page`、`total_results`、`results[]`（含 `tmdb_id`, `title`, `original_title`, `year`, `media_type`, `poster_url`, `backdrop_url`, `vote_average`, `overview`）；无 `tmdb_id` 时用片名搜索并取首条的 `tmdb_id` 兜底 |
| 候选分享列表 | `GET /api/media/shares` | `tmdb_id`, `media_type`（`movie`/`tv`）, `season?` | 解析 `available_seasons`（`season`, `share_count`）、`shares_count`、`total_shares_count`、`shares[]`（完整字段见下方模型规范）；若条目已 `is_unlocked == true` 且带链接，自动刷新本地 **24h TTL** 解锁缓存 |
| 资源解锁 | `POST /api/shares/unlock` | JSON: `share_id`（必填）, `resource_id?`, `turnstile_token?`, `tmdb_id?`, `media_type?`, `season?` | `code` 兼容 `"ok"` / `"success"` / 空串（且带有效链接）记为成功，写入本地 24h 缓存并刷新 `/api/status`；仅当 `code` 为 `"turnstile_failed"` 或 `"turnstile_required"` 时唤起 Turnstile 弹窗；若返回 `ok` 但缺链接，回退重查 `GET /api/media/shares` 匹配同 `share_id` 提取凭据 |
| 每日签到 | `POST /api/signin` | JSON: `mode`（默认 `normal`，另有 `lucky`） | 区分 `code == "ok"` 与 `"already_signed"`，读取 `points_added`，失败如实报错不误报 |
| 预取网关 Cookie | `GET /api/auth/cookies` | 无 | 读取 `cookie_string`，拆分后为 `m.dian115.com` 与 `.dian115.com` 预注入 `WKHTTPCookieStore` |
| 回传登录会话 | `POST /api/auth/session` | JSON: `cookies[]`, `user_data?`, `cookie_string?` | 每条 cookie 结构：`{"name","value","domain","path"}`；发送超时 **10s**、接收超时 **20s**；连接/超时类错误自动间隔 1s **重试 1 次**；检查响应 `success == true`，失败读取 `message` / `detail`；禁止提交空 `cookies` |
| 115 转存代理 | `POST /api/pan115/transfer` | JSON: `media_type`, `cid`, `cookie`, `share_url?`, `receive_code?`, `magnet_url?`, `magnet_urls?` | 成功看 `state == true` 或 `success == true`；非凭证失效类失败自动回落 115 客户端直连 |

#### 癫影字段兼容、列表筛选与 WebView 桥接规范
1. **模型字段兼容细节（原 OmniHub 实测兼容规则）**：
   * `Dian115ShareItem` 字段：`id`, `share_kind`, `share_kind_label`, `season`, `seasons`, `episode_count`, `episodes`, `resolution`, `source`, `video_codec`, `audio_codec`, `hdr`, `has_chinese_subtitle`, `total_size_human`, `total_size_bytes`, `unlock_cost`, `file_name`, `file_extension`, `file_list[]`, `tag_raw`, `sharer_name`, `sharer_role`, `is_vip_sharer`, `created_at`, `use_count`, `is_unlocked`, `url_115`, `share_url`, `share_code`, `receive_code`, `magnet_url`, `urls[]`。
   * **注意渠道判定兼容**：网关文档中可能写 `magnet`，但 OmniHub 实测模型实际判定 `is115 = (share_kind == "115" || share_kind_label.contains("115"))`，`isMagnet = (share_kind == "offline" || share_kind == "magnet" || share_kind_label.contains("磁力"))`（务必同时兼容 `"offline"` 与 `"magnet"`）。
   * 链接字段回退提取：`shareUrl` 依次取 `share_url ?? url_115 ?? ""`；离线链接列表从 `urls ?? magnet_urls`、`url`、`magnet_url ?? magnet`、`tag_raw`（仅当包含 `ed2k://` 或 `magnet:?`）统一抽取。
   * `Dian115UnlockResult` 兼容：`receiveCode` 依次取 `receive_code ?? code_pwd ?? password ?? ""`；`pointsCost` 取 `points_cost ?? cost ?? 0`；`unlockedAtTimestamp` 取 `unlocked_at`（毫秒时间戳）。
2. **列表筛选与排序规则**：
   * 分辨率筛选：`all` / `4K`（匹配 `4K` 或 `2160`） / `1080P`（匹配 `1080`）；
   * 渠道筛选：`all` / `115` / `offline`；仅中字开关（`hasChineseSubtitle`）；分季筛选（`season == filter` 或 `seasons` 按 `[, -]` 切分后包含）；
   * 排序默认 `size_desc`（`totalSizeBytes` 降序），支持切换 `use_desc`（热度降序）、`date_desc`（时间降序）。
3. **ResourceKey XOR 编码算法（一字不差移植）**：
   * 固定密钥字节：`xorKeys: [UInt8] = [55, 161, 92, 233]`
   * 构造原文字符串：`1|tmdb|<movie|tv>|<tmdbId>|<season>`（电影/未分季 `season = 0`）
   * UTF-8 编码后逐字节异或：`rawBytes[i] ^ xorKeys[i % 4]`
   * 标准 Base64 编码后再做 URL-safe 替换：`+` → `-`，`/` → `_`，移除 `=` 填充。
   * 验证页 URL：有有效 `tmdbId > 0` 时加载 `https://m.dian115.com/r/<key>`；否则加载 `https://m.dian115.com/`。
4. **Turnstile 验证弹窗（`Dian115TurnstileVerifySheet`）**：
   * 加载目标页前先请求 `GET /api/auth/cookies` 并向 `m.dian115.com` 与 `.dian115.com` 写入 `WKHTTPCookieStore`。
   * 页面加载完成后注入容器与显式 Turnstile：`https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit`
   * 参数：`sitekey: "0x4AAAAAADi7p3XK5mZ5PKSv"`，`action: "portal_unlock"`，`theme: "dark"`，`language: "zh-CN"`。
   * 注册 `WKScriptMessageHandler` 名称 **`DianUnlockBridge`**：验证回调发送 `{ "type": "token", "token": token }`（收到后直接调 `/api/shares/unlock`）；同时保留 `window.fetch` 拦截 `/unlock`、`/portal` 响应并按 `code: "ok"` 转发的兜底逻辑。
5. **授权续期弹窗（`Dian115LoginSheet`）**：
   * 加载 `https://m.dian115.com/login`，设置移动端 Safari UA；注册 `WKScriptMessageHandler` 名称 **`DianLoginBridge`**。
   * 登录页进入时先清理旧的 `localStorage.removeItem('portal_user')` / `sessionStorage.removeItem('portal_user')` 防误判；监听 `[name="cf-turnstile-response"]` 值长度 > 20 后可自动滚动/点击登录按钮（**不在客户端代填任何账号密码**）；监听 `storage` 事件与 1s 定时器检查 `localStorage.getItem('portal_user')`。
   * 检测到登录完成（离开 `/login`、`DianLoginBridge` 收到 `event == "login_success"`、或读取到 `portal_user`）后，通过 `WKHTTPCookieStore.getAllCookies()` 遍历 `m.dian115.com` 与 `.dian115.com` 多次重试采集完整 Cookie（含 `HttpOnly`，校验存在含 `portal` / `session` / `browser` / `token` / `auth` 的键，并用 JS `document.cookie` 补充非 `HttpOnly` 键），然后提交 `POST /api/auth/session`。

---

### 4.2 PanSou 客户端（`PansouClient`）
* **默认 Host**：`https://mp.215736296.xyz/pansou`（历史内网 `http://192.168.50.81:8888` 迁移规则一致；支持自定义 Host 与可选 Bearer Token）。
* **接口**：
  * `GET /api/health`（4s 收发超时）
  * `GET /api/search`：参数 `kw`、`res=merge`、可选 `cloud_types`、`refresh`；若配置了 Token 则附带 Header `Authorization: Bearer {token}`。
  * 响应原始单条结构（位于 `data.merged_by_type[typeKey][]`）：`url`、`urls[]`、`password`、`note`、`datetime`、`source`、`images[]`。
* **解析、提取与测容规则**：
  * 渠道抽取顺序：`115, quark, aliyun, baidu, xunlei, uc, tianyi, 123pan, magnet, ed2k`，并完整保留未在列表内的其余渠道。
  * **协议优先于域名判定（防误判红线）**：`PansouItemType.fromRaw` 必须**先判断 `magnet`（`magnet:?` / `magnet:?xt=`）与 `ed2k`（`ed2k://`）**，再判断 `115.com / 115cdn.com / anxia.com` 等域名，防止携带 `udp://tracker.115.com:8090/announce` 的磁力链接被误识别为 115 网盘分享导致落成垃圾 `.txt` 文件。
  * **`extractReceiveCode(url)`**：提取码优先级依次读取 URL query 参数 `password` → `pwd` → `pass`。
  * **元数据智能正则解析（从 `note` 与 `url` 提取，便于渲染统一标签与筛选）**：
    * **分辨率**：含 `4K` / `2160` / `uhd` → `"4K"`；含 `1080` / `fhd` → `"1080P"`；含 `720` → `"720P"`；
    * **视频编码**：`hevc/h.265/h265/x265` → `"HEVC"`；`avc/h.264/h264/x264` → `"H.264"`；`av1` → `"AV1"`；
    * **音频编码**：`atmos/全景声` → `"Atmos"`；`dts-hd/dtshd` → `"DTS-HD"`；`dts` → `"DTS"`；`truehd` → `"TrueHD"`；`aac` → `"AAC"`；`ac3/eac3/ddp` → `"DDP"`；
    * **HDR**：`dv/dovi/dolby vision/杜比视界` → `"DV"`；`hdr10+` → `"HDR10+"`；`hdr` → `"HDR"`；
    * **中字匹配**：包含 `中字`/`官中`/`内封中字`/`中文字幕`/`国语`/`国配`/`简繁` 任一关键词；
    * **季数提取**：正则 `[sS](0?[1-9]\d?)|第\s*([一二三四五六七八九十\d]+)\s*季`（支持中文一~十转换）；
    * **体积提取**：正则 `(\d+(?:\.\d+)?)\s*(GB|MB|TB|G|M|T)`（单字母补 `B`）；
    * **标题清洗**：取 `note` 首行，依次剥离前缀 `【标题】：`、`名称:`、`🎬`、`📺`、`📢`。
  * **115 分享免登快照测容**：`GET https://webapi.115.com/share/snap?share_code={code}&receive_code={pwd?}`（批并发限制为 3、批次间隔 150ms、内存中缓存结果）：
    * 当 `state != true` 时标记为失效（读取 `error` 默认 `"分享已失效"`）；
    * 成功时从 `data.shareinfo.file_size` 读取字节数并格式化（B/KB/MB/GB/TB）、从 `data.shareinfo.share_title` 读取标题、从 `data.count` 读取文件数。

---

### 4.3 115 网盘直连与扫码协议（`Pan115Client` & `One115QrLoginClient`）
* **默认配置与存储**：
  * `defaultMovieCid = "3374319270869599334"`、`defaultTvCid = "3374342216908539463"`。
  * 媒体类型智能识别 `isMovieType`：若 `Dian115ShareItem` 存在 `season > 0`、`seasons` 非空且非 `"0"`、或 `episodeCount > 0`，一律判定为剧集（走 `tvCid`）；其次看 `mediaType` 是否包含 `movie/电影` 或 `tv/剧/show/series/anime`。
  * **Cookie 安全存储与脱敏**：Cookie 存入 **iOS Keychain**；编辑回填时使用 `maskCookie`（保留 `key=`，value 只露前 2 位后接 `***`），保存前若输入框仍是脱敏文本则视作未修改，**严禁把脱敏串覆盖真实 Cookie**。状态摘要脱敏显示为 `UID: xxx***`。
* **凭证探针**：
  * `GET https://aps.115.com/natsort/files.php?aid=1&cid=0&offset=0&show_dir=1&limit=1&format=json`
  * `state == true` → `.online`；`errno == 99` 或文本包含 `请先登录` / `请重新登录` → `.offline`。
* **115 扫码登录协议**：
  1. `GET https://qrcodeapi.115.com/api/1.0/web/1.0/token` → 解析 `{uid, time, sign}`（官方 TTL **120s**，最大自动刷新次数 `3`）。
  2. CoreImage `CIFilter.qrCodeGenerator()` 本地生成二维码：`https://115.com/scan/dg-{uid}`。
  3. 每 **500ms** 轮询 `GET https://qrcodeapi.115.com/get/status/?uid=...&time=...&sign=...&_=<ms>`，状态值：`0` 等待扫码 / `1` 已扫码待确认 / `2` 已确认 / `-1,-2` 或 `state != true` 过期；**必须监听 SwiftUI `scenePhase` 回到 `.active` 时补轮询**，防止用户切去 115 App 授权期间后台定时器暂停。
  4. 确认后 `POST https://passportapi.115.com/app/1.0/{channel}/{channelVer}/login/qrcode`（支持 32 位随机 hex `device_id`，`country="CN"`，`account=uid`，`passwd=uid`，`application/x-www-form-urlencoded`），校验返回 `data.cookie` 必须包含 `UID`、`CID`、`SEID`。**4 种设备身份精确参数**：
     * `web`（网页端，默认）：`channel="web"`, `channelVer="1.0"`, `device="Web Browser"`, `os="10.0"`, `version="1.0"`, `app="web"`
     * `android`（手机客户端）：`channel="android"`, `channelVer="5.0.1"`, `device="Android"`, `os="android"`, `version="8.0.20.0"`, `app="android"`
     * `ios`（iOS 客户端）：`channel="ios"`, `channelVer="5.0.1"`, `device="iPhone"`, `os="17.0"`, `version="8.0.20.0"`, `app="ios"`
     * `tv`（电视版）：`channel="tv"`, `channelVer="1.0"`, `device="TV"`, `os="10.0"`, `version="1.0"`, `app="tv"`
* **网关转存失败与错误码处理**：
  * 若 `/api/pan115/transfer` 返回 `errno` 为 `990002`、`4100026`、`911` 或含 `未登录` / `验证账号` / `登录已超时`，**立即标记本地 115 Cookie 离线并直接提示用户更新 Cookie，不走直连兜底**；其余网关异常则自动走客户端直连兜底：
    * 直连离线：`POST https://115.com/web/lixian/?ct=lixian&ac=add_task_url`（`url`, `wp_path_id`，多链接间隔 **120ms**，`errcode == 10008` 视为已存在并计为成功，`errno == 911 / 990002` 标记离线）。
    * 直连分享：`GET https://webapi.115.com/share/snap` 提取 `data.list` 中的 `file_id / fid / cid` 逗号拼接 → `POST https://webapi.115.com/share/receive`（必须带 `Referer: https://115.com/s/{shareCode}?password={code}`）。
* **`collectOfflineUrls` 防污染护栏（单元测试必测项）**：
  * **数据来源隔离**：仅从 `magnetUrl` / `magnetUrls` 采集，**绝不把 `PansouItem.urls` 喂给离线下载采集器**。
  * **合法磁力校验 `isValidMagnetLink`**：`xt=urn:btih:` 后哈希必须满足 **40 位十六进制 `^[0-9a-fA-F]{40}$` 或 32 位 Base32 `^[A-Z2-7]{32}$`**（拦截截断无效磁力）；`xt=urn:btmh:` 需满足 `^[0-9a-fA-F]{8,}$`。
  * **网盘分享域名拦截**：链接包含 `115.com`, `115cdn.com`, `anxia.com`, `quark.cn`, `alipan.com`, `aliyundrive.com`, `baidu.com`, `xunlei.com`, `drive.uc.cn`, `189.cn`, `123pan.com` 的一律拦截归入 `panShareUrls`，非协议纯文本（如 `swsaoay36l0`）归入 `droppedTexts` 并在结果提示中如实报告被拦截数。

---

## 五、三层低耦合架构与文件规划

```text
MoviePilot-App (v2)
├── ios/
│   ├── OmniHubKit/                     # 【Layer 1】完全独立本地 Swift Package（不修改上游 ios/Package.swift）
│   │   ├── Package.swift               #   仅依赖 Foundation / Security / CryptoKit，strict Swift 6
│   │   ├── Sources/OmniHubKit/
│   │   │   ├── Models/                 #   Dian115Models, PansouModels, Pan115Models
│   │   │   ├── Domain/                 #   OfflineUrlValidator, PansouMetadataParser, Dian115ResourceKey
│   │   │   ├── Storage/                #   Pan115KeychainStore, OmniHubSettingsStore, UnlockCache
│   │   │   └── Services/               #   Dian115Client, PansouClient, Pan115Client, One115QrLoginClient
│   │   └── Tests/OmniHubKitTests/      #   覆盖 XOR、截断磁力、115 tracker 优先、extractReceiveCode、脱敏、24h TTL
│   │
│   └── MoviePilot/OmniHub/             # 【Layer 2】独立原生 UI 层（整体放入独立目录/Folder Group）
│       ├── Integration/
│       │   ├── OmniHubDesignBridge.swift   # 唯一引用 NativeDesignSystem 的文件，上游改视觉只改此文件
│       │   └── OmniHubEntryBridge.swift    # 对上游暴露标准入口与 OmniHubMediaContext
│       ├── State/
│       │   └── OmniHubStore.swift          # @MainActor ObservableObject 状态总线
│       ├── Pages/
│       │   └── OmniCloudResourceSearchPage.swift  # 独立「网盘资源搜索页」（PanSou 直搜 + 癫影关键词下钻）
│       ├── Views/
│       │   ├── Dian115ShareView.swift & Dian115ShareCard.swift
│       │   └── PansouShareView.swift  & PansouShareCard.swift
│       ├── Sheets/
│       │   ├── SearchSourceSelectorSheet.swift
│       │   ├── Pan115TransferConfirmSheet.swift
│       │   ├── One115QrLoginSheet.swift
│       │   ├── Dian115AuthWebSheet.swift
│       │   └── Dian115TurnstileVerifySheet.swift
│       └── Settings/
│           └── OmniHubSettingsPage.swift
│
│   # 【Layer 3】上游最小钩子层（每处 2~12 行，统一用 // MARK: - OmniHub Hook Begin/End 包裹）
│   # - ios/MoviePilot/NativeV2/Pages/NativeMediaDetailPage.swift
│   # - ios/MoviePilot/NativeV2/Pages/NativeMediaServerDetailPage.swift (按确认结果决定)
│   # - ios/MoviePilot/NativeV2/Pages/NativeExplorePage.swift           (按确认结果决定)
│   # - ios/MoviePilot/NativeV2/NativeV2MainShell.swift
│   # - ios/MoviePilot/NativeV2/Pages/NativeMoreHubPage.swift
│   # - ios/MoviePilot/NativeV2/NativeMediaSearchPage.swift             (按确认结果决定)
│   # - ios/MoviePilot/NativeV2/Pages/NativeSettingsHubPage.swift
│   # - ios/project.yml & ios/MoviePilot.xcodeproj/project.pbxproj
│
├── upstream_baseline.json              # 记录当前集成的 upstream commit 与版本
├── scripts/sync_upstream.sh            # Mac 上一键 fetch + merge upstream/v2 的辅助脚本
└── .github/workflows/omnihub-ios.yml   # 可选：不修改上游 ci.yml / release.yml
```

---

## 六、Mac 环境下双 Agent（Antigravity 执行 + Codex 监督）协同指南

用户已确认拥有可本地编译 iOS 的 Mac 环境，因此无需每步苦等云端 GitHub Actions Runner，可建立**本地高速真实闭环**。

### 6.1 职责划分与防冲突铁律
* **Antigravity（执行者，`agy`）**：唯一拥有工作区写权限的执行 Agent。负责编写代码、运行单测与 Xcode 构建、提交 Git 里程碑。
* **Codex（监督者 & 验收官，`codex exec --sandbox read-only` 或 Codex App）**：**强制只读**。绝不直接改源码，专门负责：
  1. 对照本文档核查 Antigravity 的改动是否遵守低耦合与 100% 接口复用规范；
  2. 核对 Mac 本地真实测试与构建退出码及日志；
  3. 发现缺陷时开具精确返工清单打回 Antigravity 修复；确认通过后签发下一里程碑指令。

### 6.2 推荐自动化闭环模式

#### 模式 A：外部主编排循环（Codex / 调度脚本驱动 `agy` 无头模式 ✅ 推荐）
1. 在项目根目录维护状态文件 `EXECUTION_STATE.json`（记录当前里程碑 `M0`~`M4`、重试次数、历史 verdict）。
2. 每一步由总控调用 Antigravity 无头执行（需预先授权 CLI 免交互或使用 `--mode auto`）：
   ```bash
   agy -p "<当前里程碑详细指令>" --mode auto --output-format json
   ```
3. Mac 本地自动执行硬校验命令（不同阶段跑对应门禁，见 6.3 节）。
4. 调用 Codex 只读验收并强制按 Schema 输出 JSON 裁决：
   ```bash
   codex exec "对照 docs/PROJECT_HANDOFF_MAC.md，审查当前 git diff 与本地构建测试日志，检查是否满足当前里程碑全部标准，禁止修改任何文件" \
     --sandbox read-only \
     --output-schema ./review-schema.json \
     -o ./review-result.json
   ```
   参考 `review-schema.json`：
   ```json
   {
     "$schema": "https://json-schema.org/draft/2020-12/schema",
     "type": "object",
     "additionalProperties": false,
     "required": ["milestone", "verdict", "issues", "next_instruction"],
     "properties": {
       "milestone": { "type": "string" },
       "verdict": { "type": "string", "enum": ["approve", "reject"] },
       "issues": {
         "type": "array",
         "items": { "type": "string" }
       },
       "next_instruction": { "type": "string" }
     }
   }
   ```
5. 若 `verdict == "reject"`，把 `issues` + `next_instruction` 通过 `agy -p "..." --conversation <conversation_id>` 发回 Antigravity 原会话自动修复；若 `"approve"`，推进 `EXECUTION_STATE.json` 到下一个里程碑并开启新干净会话（避免上下文腐烂）。

#### 模式 B：Antigravity 主跑 + `Stop` 钩子强卡点（备选）
若在 Antigravity 会话内主跑，可在仓库配置 `.agents/hooks.json` 的 `Stop` 钩子 + 将只读 `codex exec` 封装为本地 Reviewer MCP（或通过 `mumo` 插件调用外部模型）：每当 Antigravity 准备停止时，`Stop` 钩子核验本阶段 `review-result.json` 是否为 `"approve"` 且本地构建已通过；未通过则向 stdout 返回 `{"decision": "continue", "reason": "..."}` 强制续跑，也可搭配 `/goal` 防提前终止。

### 6.3 分阶段里程碑与 Mac 本地硬性验收门禁

| 里程碑 | Antigravity 交付范围 | Mac 本地编译器/单测门禁 | Codex 监督重点审核项 |
|---|---|---|---|
| **M0：基线与规范初始化** | 拉取 `MoviePilot-App` `v2`、建 `upstream`/`origin` 远端、`upstream_baseline.json`、`scripts/sync_upstream.sh` | `zsh tools/ios/test-core.sh` 原版先全绿；检查 Xcode / XcodeGen 版本就绪 | 未破坏原版工程与脚本；用户第七节的 6 项决策已写入正式配置 |
| **M1：纯业务核心包 `ios/OmniHubKit/`** | 实现 Models / Domain / Storage / 4 大 Client 及全部 `OmniHubKitTests` | `swift test --package-path ios/OmniHubKit`（全绿零警告）+ `zsh tools/ios/test-core.sh` | **逐字段核对第 4 节接口清单，确保零新增接口**；未修改 `ios/Package.swift`；零 `SwiftUI`/`MoviePilotAPI` 依赖；XOR、磁力校验、115 tracker 优先均已测到 |
| **M2：独立原生 UI 层 `ios/MoviePilot/OmniHub/`** | 实现 `OmniHubDesignBridge`、`OmniHubEntryBridge`、`OmniHubStore`、`OmniCloudResourceSearchPage`、视图、弹层、设置页，并挂载工程 | `xcodebuild` 编译主 Scheme（至少先过 iOS build / archive） | `NativeDesignSystem` 仅出现在 `OmniHubDesignBridge.swift`；`WKWebsiteDataStore` 与 `TokenStore` 严格隔离；上游业务 `.swift` 文件零修改 |
| **M3：上游最小钩子接入（Layer 3）** | 在 `NativeMediaDetailPage`、`NativeV2MainShell`、`NativeMoreHubPage`、`NativeSettingsHubPage` 等约定位置插入单行/薄钩子 | `xcodebuild` 全量编译通过 + 跑 UI/核心测试 | **逐行审 `git diff`**：上游文件改动仅限 `// MARK: - OmniHub Hook` 区域且每处精简；原有 PT 搜索、无搜索权限兜底逻辑完好无损 |
| **M4：真机 IPA 构建与合并演练** | 按目标版本号生成 IPA 产物；做一次模拟 `git merge upstream/v2` 演练验证冲突面 | `bash tools/ios/build-ipa.sh 2.0.3` + `python3 tools/ios/verify-ipa.py ...`（按 Bundle ID 策略） | IPA 校验全绿、无签名证书误注入、上游合并演练无结构性冲突 |

---

## 七、动工前必须向用户确认的 6 项工程决策（当前尚未拍板）

> **致 Mac 端 Codex / Antigravity**：以下 6 项在之前的对话中尚未最终确认。请在读取本文档后、正式启动 M0 编码前，先精简列出并请用户确认：

1. **资源搜索页交互形态与入口设计**：
   * 影视详情页点击「搜索资源」：沿用“先弹出三渠道选择 Sheet（PT / 癫影 / PanSou）→ 再打开对应视图”，还是做成单页顶部三段切换（`PT 站点` / `癫影 115` / `PanSou`）？另外，详情页内的癫影/PanSou 结果倾向 **Push 推入全屏页面** 还是 **Bottom Sheet 弹窗**？
   * 独立的 `OmniCloudResourceSearchPage` 除了放在「更多 → 资源与媒体流转」下，是否需要在全局搜索页 `NativeMediaSearchPage`、媒体库详情页 `NativeMediaServerDetailPage`、探索页长按菜单同步挂载入口？
   * 剧集分季卡片行是否同步增加“搜本季网盘资源”快捷入口？
2. **Bundle ID 与多端共存策略**：
   * 沿用官方 `com.moviepilot.app`（`verify-ipa.py` 默认校验它），还是改为独立 Bundle ID（如自定义域名反向标识符）以便与官方原版或旧 OmniHub 同机自签共存？
3. **跨平台维护与发布范围**：
   * 本仓库是否仅维护与打包 **iOS 无签名 IPA**（保持上游 Android/鸿蒙代码原封不动，不在本次改动或 CI 范围内）？
4. **OmniHub 其余功能是否本次迁入**：
   * 本期是否严格聚焦 **癫影 115 + PanSou + 115 扫码/Cookie 转存 + 独立网盘资源搜索页**？原 OmniHub 中的「GitHub Actions 构建进度 / 内部更新日志 / 豆瓣短评弹幕」本阶段是否暂不引入以保持最小耦合？
5. **权限边界、默认服务地址与仓库可见性**：
   * **权限策略**：无官方 PT `search` 权限的普通成员，是否允许看到并使用网盘搜索（PanSou / 癫影）？
   * **默认值**：默认服务端地址是否继续沿用 `https://mp.215736296.xyz/dian115`、`https://mp.215736296.xyz/pansou` 及 `movieCid = 3374319270869599334`、`tvCid = 3374342216908539463`？
   * **仓库性质**：目标远程 Git 仓库计划设为 **Private** 还是 **Public**（注意上游 `MoviePilot-App` 为 `GPL-3.0-only`）？
6. **原生端轻量远程配置预留**：
   * 第一版是先坚持“纯本地持久化 + 设置页手动改 Host”（零外部配置源依赖），还是希望预留一个可从指定 Raw URL 拉取静态 JSON 覆盖默认 Host / Turnstile sitekey 的轻开关？
