MoviePilot **`2.0.7`** 为 **iOS / iPadOS 专属修复版本**（本次不发布 Android 与 HarmonyOS 安装包）。

### 修复内容

- **修复订阅数据卡片点击「规则」按钮闪退问题**：
  - 根因定位：订阅列表页存在竞争性的弹窗（sheet）状态切换，同时订阅编辑器在 Swift Concurrency 中使用 `async let` 并发加载可选配置时，因视图取消或销毁阶段的资源释放竞态引发崩溃。
  - 修复方案：理顺订阅页弹窗展示生命周期，并将编辑器可选配置请求改为按顺序加载（sequential loading）且保持取消安全（cancellation-safe），消除并发拆解导致的崩溃风险。

### 安装包说明

| 平台 | 版本 | 产物文件 | 适用设备与安装说明 |
| :--- | :--- | :--- | :--- |
| **iOS / iPadOS** | `2.0.7` | `MoviePilot-2.0.7-ios-unsigned.ipa` | 需要 **iOS 16+**（小组件需 **iOS 17+**）。该 IPA 为未签名包，下载后需使用个人或企业证书重签安装（如需使用小组件，重签时请保留一致的 App Groups 配置）。 |

Release 同时提供校验文件 `SHA256SUMS`。
