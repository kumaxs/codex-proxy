# Codex Proxy：macOS 本地中继（非官方）

![Codex Proxy 图标](assets/Codex-Proxy-icon-1024.png)

English summary: Codex Proxy is an unofficial macOS utility. Chromium/WebView traffic from the explicitly launched ChatGPT app uses the configured HTTP(S) upstream directly via `--proxy-server`. Bundled Codex CLI/app-server traffic uses the loopback relay (default `127.0.0.1:29759`) and then the same upstream. Current Space/Pages compatibility also forces the app-supported CLI transport for the durable host, avoiding an otherwise direct cloud WebSocket.

## Antigravity 接入

Antigravity 可复用本项目现有的上游代理和本机 relay。部署及验收步骤见 [docs/ANTIGRAVITY_PROXY.md](docs/ANTIGRAVITY_PROXY.md)。请使用专用的 **Antigravity Proxy.app** 或 `bin/launch-antigravity-proxied.sh` 启动；直接打开原始 Antigravity.app 不会自动继承本项目的进程级代理环境。

> 本项目是社区维护的非官方 macOS 工具，不是 OpenAI、ChatGPT 或 Codex 的官方组件。相关名称和商标归各自权利人所有。

## 用途与边界

本项目对**显式启动的** ChatGPT 使用两条受控路径：GUI/Chromium/WebView（包括 Space 的页面、站点、图像和模板目录）通过 `--proxy-server` 直接使用用户指定的 HTTP(S) upstream；bundled Codex CLI/app-server 通过进程级 HTTP(S) proxy 进入本机 relay，再连接同一 upstream。新版 Space/Pages 的 durable host 强制使用应用自带的 CLI/stdio 回退，避免其生产云 WebSocket 绕过代理直连。relay 默认监听 `127.0.0.1:29759`。

它不会：

- 修改 macOS 系统代理、网络设置、钥匙串或系统 CA 信任库；
- 修改、注入或替换官方 `ChatGPT.app`；
- 给 ChatGPT 进程安装 `KeepAlive`、自动重启或守护式循环；
- 在 relay/upstream 失败时主动另行启动一次普通直连；launcher 没有 direct-launch fallback，但 GUI/Chromium 等子进程是否遵守环境变量仍需业务验证；
- 代替用户向 upstream 提供凭据。`--upstream-url` 禁止 userinfo、路径、查询字符串和片段。

relay 的 LaunchAgent 可以使用 `KeepAlive=true` 维持 relay 服务；这只适用于 relay 进程，不适用于 ChatGPT/Codex。

## 架构

```mermaid
flowchart LR
  subgraph P[用户显式启动的进程范围]
    L[Codex Proxy.app 或 launch-codex-proxied.sh] --> C[ChatGPT.app + Codex helper]
    C -->|Chromium / WebView<br/>--proxy-server| U
    C -->|Node realtime + Codex app-server<br/>HTTP_PROXY / HTTPS_PROXY + origin CA| R[loopback relay<br/>127.0.0.1:29759]
  end

  subgraph H[本机服务]
    R --> M[mitmdump / mitmproxy<br/>--mode upstream:URL]
    A[LaunchAgent<br/>RunAtLoad + KeepAlive=true] --> R
    M --> F[relay.log / launcher.log<br/>runtime 状态]
  end

  M --> U[用户显式提供的<br/>HTTP(S) upstream]
  U --> T[目标服务]
  C -. launcher 失败路径：不主动普通启动 .-> X[拒绝普通直连 fallback]
  S[系统代理、官方 ChatGPT.app、<br/>系统 CA 信任库] -. 保持不变 .- C
```

relay 监听地址只能是 loopback（`127.0.0.1`、`localhost` 或 `::1`）。默认配置把 `127.0.0.1:29759` 传给 mitmdump；`--listen-host` 和 `--listen-port` 可以在安装时显式调整。

## 支持范围

- 目标平台：macOS。
- 当前验证边界：macOS 26、arm64。
- Intel Mac 和其他 macOS 版本没有当前项目验证保证；升级系统或更换架构后请自行做完整业务验证。
- 仓库当前提供源码和本地构建流程；`build-app.sh` 生成的是 ad-hoc 签名应用，不是 Developer ID 签名或 Apple 公证的发行包。
- Remote 连接和图片上传/加载必须由你的真实业务操作验证，本项目不保证其可用性、账号状态或服务端行为。
- 已观察到的 `5/5` 只针对某一类 Responses WebSocket 重试问题，不能推导为 Remote、图片或所有网络错误都会修复。

## 前置条件

- 可用的 macOS `/bin/zsh`、`launchctl`、`curl`、`nc`、`lsof`、`plutil`、`osacompile`、`osadecompile` 和 `codesign`；
- 已安装且可执行的 `mitmdump`（安装器不会替你下载或安装它）；
- 已安装的官方 ChatGPT.app，且其 `Contents/MacOS/ChatGPT` 可执行；bundled Codex 优先识别新版 `Contents/Resources/codex-cli/bin/codex`，同时兼容旧版 `Contents/Resources/codex`；
- 一个你有权使用的 HTTP 或 HTTPS upstream 代理 URL。

## 安装

安装器要求同时提供 `--upstream-url` 和 `--mitmdump`，两者都没有默认值。URL 只能是无凭据的 HTTP(S) authority，例如 `http://proxy.example:3128`；不要把用户名、密码、token 或其他秘密写进 URL。

安装、重装或卸载前请先退出 ChatGPT/Codex 和 `Codex Proxy.app`。生命周期脚本会检查这些进程并 fail-closed；它们不会替你发送 TERM，也不会在应用仍运行时重启或拆除 relay。

```bash
cd /path/to/codex-proxy
/bin/zsh scripts/install.sh \
  --upstream-url 'http://proxy.example:3128' \
  --mitmdump '/absolute/path/to/mitmdump'
```

默认是 `--no-start`：安装会写入本地 runtime、应用图标和 relay LaunchAgent plist，但不会触碰 launchd 中的现有 job。需要在安装时启动 relay 时才加 `--start`；也可以安装后按下节中的 `start-relay.sh` 显式启动。

常用可选参数：

```text
--listen-host HOST       loopback 主机，默认 127.0.0.1
--listen-port PORT       relay 端口，默认 29759
--chatgpt-app-path PATH  官方 ChatGPT 可执行文件路径
--passthrough REGEX      原样传给 mitmproxy --ignore-hosts
--dry-run                只校验并打印计划，不写入安装目标
```

当前动态 launcher 要求安装使用当前用户 HOME 派生的固定 runtime：`~/Library/Application Support/Codex Proxy`；传入其他 `--home` 会被拒绝。安装成功后，应用默认在 `~/Applications/Codex Proxy.app`。图标用于启动本项目的本地 launcher；它不是官方 ChatGPT 应用图标，也不代表官方背书。

## 常用命令

下面的 `RUNTIME` 和 `CONFIG` 指向默认安装位置。安装使用仓库中的 `scripts/`；安装后的 `bin/` 会被复制到 runtime 中，也可以直接使用仓库中的同名脚本。

```bash
RUNTIME="$HOME/Library/Application Support/Codex Proxy"
CONFIG="$RUNTIME/config/codex-proxy.conf"
```

启动或检查 relay：

```bash
bin/start-relay.sh --config "$CONFIG"
```

`start-relay.sh` 会拒绝未知端口监听者；job 未加载时才 bootstrap，已加载且 plist/label/PID 身份全部匹配时会受控 kickstart，使配置修改确实生效。因为 kickstart 会短暂重启 relay，它在任何 launchd 动作前都会拒绝仍在运行的 ChatGPT/Codex；请先退出应用。完成后它会重新核对唯一监听 PID 和 HTTP 健康状态。

查看当前 upstream、relay 和 ChatGPT/Codex 进程状态：

```bash
bin/launch-codex-proxied.sh --config "$CONFIG" --status
```

健康检查：

```bash
bin/proxy-health.sh --config "$CONFIG" --local-only
bin/proxy-health.sh --config "$CONFIG" --http-only
bin/proxy-health.sh --config "$CONFIG" --full
```

`--local-only` 只验证 upstream/relay 监听端口和 CA 证书包；正常启动使用此模式。远端 HTTPS/WebSocket 探针是按需诊断：`--http-only` 检查 HTTPS，`--full` 还运行 Codex doctor 和 WebSocket 端点检查。诊断失败不阻断正常启动。

网络审计：

```bash
bin/openai-network-audit.sh --config "$CONFIG"
bin/openai-network-audit.sh --config "$CONFIG" --codex-doctor
```

显式启动并做 ChatGPT 主进程、Codex app-server 环境和 socket 校验（launcher 不会使用普通直连回退）：

```bash
bin/launch-codex-proxied.sh --config "$CONFIG" --launch-and-verify
```

卸载：

```bash
/bin/zsh scripts/uninstall.sh --home "$RUNTIME"
```

默认卸载会 bootout relay job，移除 runtime 的 `bin/`、`lib/`、安装 manifest、应用和 plist，但保留 runtime 内的 `RUNTIME.md` 以及 `config/`、`mitmproxy/`、`launcher.log` 与 `relay.log`，便于说明、审计和复现。确认要删除整个 runtime 时：

```bash
/bin/zsh scripts/uninstall.sh --home "$RUNTIME" --purge-runtime --yes
```

`--purge-runtime` 必须和 `--yes` 一起使用；它还会删除上述保留文件。卸载的 `--home` 用于精确指定**当前用户 HOME 所对应的已安装 runtime**；manifest 仍会拒绝指向其他 HOME 的应用或 plist。卸载行为和持久文件见 [docs/RUNTIME.md](docs/RUNTIME.md)；安装器也会把这份说明复制为 runtime 根目录的 `RUNTIME.md`。

## 配置与 PASSTHROUGH_REGEX

安装写入的 `config/codex-proxy.conf` 只接受以下键：

| 键 | 含义 |
| --- | --- |
| `UPSTREAM_PROXY_URL` | Chromium/WebView `--proxy-server` 与 relay 共用的 HTTP(S) upstream authority；禁止 userinfo、路径、查询和片段。 |
| `LISTEN_HOST` | relay loopback 绑定地址。 |
| `LISTEN_PORT` | relay 监听端口，默认 `29759`。 |
| `MITMDUMP_PATH` | 已存在且可执行的 mitmdump 绝对路径。 |
| `CHATGPT_APP_PATH` | 官方 ChatGPT `Contents/MacOS/ChatGPT` 绝对路径。 |
| `PASSTHROUGH_REGEX` | 传给 mitmdump `--ignore-hosts` 的扩展正则；空值表示不设置该参数。 |

`PASSTHROUGH_REGEX` 是 mitmproxy 的 **ignore-hosts 精确语义**：脚本把字符串原样作为一个 `--ignore-hosts` 参数传入，匹配的主机跳过 TLS interception；这不是系统代理白名单，也不是 launcher 的直连回退开关。匹配后的具体转发方式由 mitmproxy 当前 mode（本项目默认是 upstream mode）决定。默认安装值 `.*:443$` 对标准 TLS/WSS 443 进行端到端证书透传；此模式下 CLI 使用 macOS 系统 CA。原有显式自定义 MITM 配置不自动改写。具体匹配细节以所用 mitmproxy 版本为准。

## MITM 安全边界与隐私

默认 443 TLS 透传不进行 HTTPS 解密；若用户明确覆盖 PASSTHROUGH_REGEX 以启用 TLS interception，relay 的本地 CA 会重新签发被拦截的 HTTPS，因此 relay 进程及其运行目录对**经过拦截的明文**具有可见性；这包括可能的会话内容、Remote 控制流量或图片请求元数据。请只在你有权审计的设备和网络中运行，不要把 runtime CA 发给他人。

launcher 会验证 ChatGPT 主进程的 `--proxy-server` 参数、Chromium NetworkService 到 configured upstream 的实际 socket，并检查主进程的 `CODEX_APP_SERVER_FORCE_CLI=1` 及 direct-child app-server 代理环境。正常启动只执行必要的代理准备，完整 HTTPS/WebSocket 诊断可手动运行 `preflight`（可能较慢，失败不妨碍正常启动）；不会尝试无代理直连回退。进程生命周期只管理当前 ChatGPT 主进程的后代；独立长期 daemon 持有的 bundle helper 不会阻塞 GUI 重启。

如果客户端已经启动，但 postflight 诊断未能完全确认代理覆盖，launcher 只记录告警并保留已启动的客户端，不发送 TERM，也不会切换为无代理直连。可通过 `verify` 或 `status` 查看情况；更新后 Pages 适配未验证时也仅告警，不阻断普通使用。

本项目不把 CA 写入系统钥匙串，也不修改系统信任库。GUI/Chromium/WebView 直接使用 configured upstream；bundled CLI/app-server 使用 `HTTP_PROXY`/`HTTPS_PROXY` 经本机 relay 转发。relay 对标准 TLS/WSS `:443` 保留源站证书，避免 Rust/CLI WebSocket 因本地 MITM CA 产生 `UnknownIssuer`。新版 app-server 可能移除 `NODE_EXTRA_CA_CERTS`，因此只对该角色放宽这一项。

## 官方资料

- [Environment variables](https://learn.chatgpt.com/docs/config-file/environment-variables)
- [Remote connections](https://learn.chatgpt.com/docs/remote-connections)

官方资料描述的是官方产品行为；本项目只负责本机 relay 和进程级启动边界。

## 文档与贡献

- [架构](docs/ARCHITECTURE.md)
- [运行时文件与卸载](docs/RUNTIME.md)
- [故障排查](docs/TROUBLESHOOTING.md)
- [安全策略](SECURITY.md)
- [贡献指南](CONTRIBUTING.md)

贡献默认遵循 [MIT License](LICENSE)。

## Space Page realtime compatibility

ChatGPT 26.1013.40934 / build 20770 and ChatGPT 26.1016.61520 / build 21421 use the native Chromium Page WebSocket. Each build is accepted only when its exact `app.asar` asset path and SHA-256 fingerprint match the allowlist; build 21421 uses `webview/assets/app-initial-c95ddb62696e.js` with SHA-256 `6f063d287dbd012293d866f6578bc2703ab11d75b53a00273c45e36df32ce75c`. These fingerprint checks establish transport compatibility, not successful opening of an authenticated Page document. Older ChatGPT 26.930.21537 / build 12776 needs the process-scoped Page companion in addition to the Chromium/CLI proxy. Install the repository requirements into the same Python environment as `mitmdump`. Normal launches use a private CDP pipe, without changing the official app or opening a debug TCP listener. Unknown updated builds keep the ordinary proxy and explicitly report Pages as unverified. See [the repair and acceptance record](docs/PAGES_REALTIME_FIX_20261003.md), [the 2026-10-22 compatibility update](docs/DEPLOYMENT_20261022.md), and [the 2026-10-23 launcher click-to-launch repair acceptance](docs/DEPLOYMENT_20261023_LAUNCHER_FIX.md).
