# MoviePilot iOS Client

基于 MoviePilot V3 打造的原生 iOS / iPadOS 客户端（SwiftUI + Rust 共享内核），专注于个人自用的影视媒体管理、订阅追更与网盘资源检索体验。

## 主要特性

- **全原生 iOS / iPadOS 体验**：采用 SwiftUI 与原生视觉规范，支持发现、订阅、媒体库、文件管理、工作流、AI 智能助手以及桌面小组件（WidgetKit）。
- **网盘资源检索与转存**：集成多渠道网盘资源搜索、格式解析与转存辅助能力，支持在原生界面与智能助手对话中便捷联动。
- **Rust 共享核心**：协议路由、流式解析、多维资源筛选与权限校验等核心逻辑沉淀在 `shared/core-rust/`，保证稳定与高性能。

## 构建与发布

本项目目前仅维护 **iOS** 端自动构建与发布：

- **持续集成（`.github/workflows/ci.yml`）**：校验共享配置同步状态、Rust 核心单测及 iOS 核心测试与模拟器编译。
- **版本发布（`.github/workflows/release.yml`）**：在推送 `v*` 标签或手动触发发布流程时，自动构建无签名安装包 `MoviePilot-{version}-ios-unsigned.ipa`、校验文件 `SHA256SUMS` 与软件源索引 `apps.json`。

### 本地测试与打包（macOS）

```zsh
# 运行 Swift 核心单元测试
zsh tools/ios/test-core.sh

# 构建并校验无签名 IPA
bash tools/ios/build-ipa.sh "$(cat VERSION)" artifacts
```

## 许可证

- 客户端主体基于 [GNU General Public License v3.0（GPL-3.0-only）](LICENSE)。
- `server/` 目录下的各上游组件各自保留其原始开源许可证。
