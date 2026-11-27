# MoviePilot Server Monorepo (`server/`)

本目录以完整历史 `git subtree` 方式集成 MoviePilot V3 服务端、前端与插件仓库源码，与仓库根目录的全原生客户端（`ios/`、`android/`、`harmony/`、`shared/`）共同组成单一 Monorepo，便于服务端接口、前端协议、插件扩展与三端客户端的联合演进与契约对齐。

## 目录结构与上游分支

| 本地路径 | 上游 Remote | 上游仓库 | 跟踪分支 | 初始导入提交 |
| --- | --- | --- | --- | --- |
| `server/MoviePilot` | `upstream-server` | `https://github.com/jxxghp/MoviePilot.git` | `v3` | `74ab99bb0f69a280eaa0b5a778de4fc334df9652` |
| `server/MoviePilot-Frontend` | `upstream-frontend` | `https://github.com/jxxghp/MoviePilot-Frontend.git` | `v3` | `f49368ec07654c09fbe802feafd67bc3ae473666` |
| `server/MoviePilot-Plugins` | `upstream-plugins` | `https://github.com/jxxghp/MoviePilot-Plugins.git` | `main` | `9f7f5117d10144c50adcabcb62ea54b857f25419` |

各子目录均为普通受版本控制的目录（不使用嵌套 `.git` 仓库或 `git submodule`），完整保留了各自原有的仓库元数据、开发约定与 `LICENSE` 文件。

## 导入方式（Full-History `git subtree`）

本目录通过不带 `--squash` 的全历史 `git subtree add` 导入，完整保留三个上游仓库的提交历史：

```zsh
git subtree add --prefix=server/MoviePilot upstream-server v3
git subtree add --prefix=server/MoviePilot-Frontend upstream-frontend v3
git subtree add --prefix=server/MoviePilot-Plugins upstream-plugins main
```

## 后续同步上游（`git subtree pull`）

后续从上游拉取更新时，继续使用完整历史 `git subtree pull`（不要使用 `--squash`，以免破坏历史合并基线）：

```zsh
# 同步后端源码
git subtree pull --prefix=server/MoviePilot upstream-server v3

# 同步前端源码
git subtree pull --prefix=server/MoviePilot-Frontend upstream-frontend v3

# 同步插件仓库
git subtree pull --prefix=server/MoviePilot-Plugins upstream-plugins main
```

若尚未配置上游 remote，可先通过 `git remote add` 补齐对应仓库地址后再执行上述拉取命令。

## 自定义插件目录约定

自研的 **OmniHubAgentBridge** V3 插件将放在以下路径：

- `server/MoviePilot-Plugins/plugins.v3/omnihubagentbridge/`

开发该插件时请遵守 `server/MoviePilot-Plugins/AGENTS.md` 与本仓库安全边界约定。

## 许可证边界

`server/` 下的各上游组件各自保留并适用其原始许可证，互不混同，也独立于根目录客户端仓库的许可证声明：

- `server/MoviePilot`：适用 [server/MoviePilot/LICENSE](MoviePilot/LICENSE)（GNU General Public License v3.0）
- `server/MoviePilot-Frontend`：适用 [server/MoviePilot-Frontend/LICENSE](MoviePilot-Frontend/LICENSE)（MIT License）
- `server/MoviePilot-Plugins`：适用 [server/MoviePilot-Plugins/LICENSE](MoviePilot-Plugins/LICENSE)（GNU General Public License v3.0）
- 根目录原生客户端部分（`ios/`、`android/`、`harmony/`、`shared/` 等）：适用根目录 [LICENSE](../LICENSE)（GNU General Public License v3.0）

## 安全与运行期数据边界

- **严禁将任何凭据或运行期数据放入 `server/` 下**：包括但不限于真实 API Token、Bridge Key、Cookie、HTTPS 证书/私钥、用户个人数据、本地配置数据库、缓存或下载媒体运行产物。
- 示例与测试夹具仅允许使用脱敏占位符，严禁在源码、日志、夹具或提交历史中写入真实密钥或生产实例地址。
