# 架构说明

English summary: The relay is a process-scoped loopback mitmproxy hop. It listens on `127.0.0.1:29759` by default and forwards to the HTTP(S) upstream URL supplied at installation time. Only the relay LaunchAgent may use `KeepAlive`; ChatGPT/Codex is never installed as a KeepAlive service, and the launcher has no ordinary direct-launch fallback.

## 菜单与转发

```mermaid
flowchart TD
    A[菜单栏] --> B[启动应用]
    A --> C[连接快照]
    C --> D[进程与 TCP 端点]
    C --> E[服务进程与分钟计数]
    B --> F[本机中继]
    B --> G[指定上游]
    F --> G
    G --> H[本机代理]
    G --> I[点对点客户端]
    I --> J[对端网关]
    J --> K[网关上的代理]
```

`app/Menu.swift` 创建状态栏按钮和原生弹出面板。程序只在点击启动按钮时打开目标应用。Antigravity 和当前版本的 ChatGPT 由启动脚本通过 macOS Launch Services 打开。脚本核对应用包的主程序，在干净的环境里用 `open -a` 指定应用路径，通过 `--env` 和 `--args` 传递本次代理设置。仅 ChatGPT 构建 12776 保留依赖私有管道的旧启动方式。已配置双机路径时，Gemini 通过系统应用启动接口接收本次进程的代理变量。已运行应用只切换到前台。

`app/status.py` 只把聚合结果交给界面。它关联本机进程、监听端口和 launchd 作业 PID，按连接的目标端口计数，排除代理自身通往下一跳的连接。ChatGPT 启动参数仅用于匹配上游。服务列表显示本机可见进程，网关无法从转发连接反推出另一台机器的应用名。HTTPS 测试使用独立请求，不读取账户、Cookie 或请求正文。

`app/link.py` 提供可选的双机转发。客户端只监听本机 IPv4 回环地址，网关只监听配置的 Tailscale 地址并校验来源地址。两个地址必须是不同的共享地址。建连失败可在转发前重试一次，已经传输的数据不会重放。长连接的生命周期独立于菜单面板。

## 组件与职责

| 组件 | 实际职责 | 明确不做的事 |
| --- | --- | --- |
| `Codex Proxy.app` / `bin/launch-codex-proxied.sh` | 为 Chromium/WebView 设置上游，为 Codex 和 Node 设置进程代理和 CA。保留新版客户端原生的云端 WebSocket。 | 保留官方应用包、TLS 校验和系统代理配置。只在用户发起启动时生效。 |
| `bin/relay.sh` | 从配置读取 loopback 地址、端口、CA 目录和 upstream，执行 `mitmdump --mode upstream:<URL>`。 | 不选择或生成用户的 upstream 凭据；不把流量改成系统代理。 |
| mitmproxy / mitmdump | 在本地端口执行 HTTP(S)/WebSocket 中继和 TLS interception。 | 不代表目标服务或 upstream 的可用性。 |
| relay LaunchAgent | 安装时生成 plist；可 `RunAtLoad`，并带 `KeepAlive=true`。 | 不托管 ChatGPT/Codex。安装默认 `--no-start`，不会替用户 bootstrap job。 |
| `bin/proxy-health.sh` | 检查 upstream、relay、CA 证书包；HTTPS、Codex doctor 和 WebSocket 探针按需执行。 | 不是 Remote/图片业务验收。 |
| `bin/openai-network-audit.sh` | 用显式 proxy/CA 或配置运行 HTTP(S) 审计，可选调用 `codex doctor`。 | 不修改系统网络配置。 |

## 数据流

```mermaid
sequenceDiagram
  autonumber
  participant User as 用户
  participant C as ChatGPT/Codex 进程
  participant A as relay LaunchAgent
  participant R as 127.0.0.1:29759 relay
  participant M as mitmdump / mitmproxy
  participant U as 用户 HTTP(S) upstream
  participant T as 目标服务

  User->>C: 显式 launch-and-verify
  opt 更新后系统启动的版本缺少代理参数
    C-->>User: 启动器询问是否恢复
    User->>C: 确认后正常退出，再由启动器重新打开
  end
  C->>U: Chromium/WebView --proxy-server
  C->>R: Node realtime / Codex app-server HTTP(S) proxy
  A->>R: RunAtLoad；可选 KeepAlive=true
  R->>M: relay.sh 传入配置
  M->>U: --mode upstream:<UPSTREAM_PROXY_URL>
  U->>T: upstream 继续转发
  T-->>U: 响应或 WebSocket 帧
  U-->>M: upstream 回包
  M-->>R: 解密/重加密后的回包
  R-->>C: HTTP、HTTPS 或 WebSocket 回包
```

`UPSTREAM_PROXY_URL` 必须是 `http://` 或 `https://` authority，且不能有 userinfo、路径、查询或片段。relay 监听地址必须是 loopback，默认 `127.0.0.1:29759`；`LISTEN_PORT` 可以调整，但所有进程和探针必须使用同一配置。

Codex Proxy 与 Antigravity Proxy 共用 `UPSTREAM_PROXY_URL`。本机或经受管隧道连接的同一上游由设备配置指定；Chromium 直接使用该上游，CLI/Node 经本机 relay 再转发到该上游。不要将 macOS 默认代理或 PAC 作为隐式备用出口，保持系统代理配置独立。

## 更新与进程归属

现代版本的启动脚本在后台用 `open -W` 等待本次应用退出。退出后，只有构建号已变化、同一路径只有一个主进程且命令行未指定代理时，才提示恢复。确认后复查代理准备状态、进程身份及代理参数，向该实例请求正常退出。退出成功后复用原配置和启动锁执行 `--launch-and-verify`。

app-server 可以由主进程直接创建，也可以经过一层应用包内的 NodeService 或 Spot。核验器逐个检查服务的环境和套接字。Chromium 网络服务须由主进程直接创建。启动时连续两次看到主程序和服务才进入核验。若取样期间某个服务已经退出，重新枚举并完整核验一次。存活进程的身份、代理或网络不合规仍会报错。

## 进程级环境边界

launcher 为本次 ChatGPT/Codex 启动设置：

```text
HTTP_PROXY=<loopback relay URL>
HTTPS_PROXY=<loopback relay URL>
http_proxy=<loopback relay URL>
https_proxy=<loopback relay URL>
CODEX_CA_CERTIFICATE=/etc/ssl/cert.pem  # default :443 TLS passthrough
SSL_CERT_FILE=/etc/ssl/cert.pem
NODE_EXTRA_CA_CERTS=/etc/ssl/cert.pem
NODE_USE_ENV_PROXY=1
NO_PROXY=localhost,127.0.0.1,::1
no_proxy=localhost,127.0.0.1,::1
```

启动器清理继承的 `ALL_PROXY`、SOCKS/WS/FTP 及其他可能覆盖路由的变量。新版的 `local` 使用 stdio，`durable` 使用经 relay 的 WebSocket。仅旧版 build 12776 保留 `CODEX_APP_SERVER_FORCE_CLI=1` 和原有的 Pages 管道。

菜单包内有两个随调用退出的脚本，均复用现有代理和官方程序。

- 标准菜单配置下，`CODEX_NODE_REPL_PATH` 指向 `node-repl.sh`。桌面端为 MCP 重建环境时会把此路径写入本机 Codex 配置。脚本读取同一份经校验的代理配置，补齐 HTTP(S) 和回环例外后执行原版 `node_repl`。其他共用该配置的 Codex 客户端也可能调用此入口。回退到没有该脚本的版本时，先退出使用该配置的客户端，再让原版客户端重新生成该项并核对路径。
- 本机 Upnet 使用 `127.0.0.1:29758` 时，`GIT_SSH` 仅将 GitHub SSH 交给同一 Upnet 进程拥有的 SOCKS 端口 `29757`。端口归属不符时该操作失败，其他 SSH 主机仍按原规则连接。系统 SSH 配置保持不变。
- 跨机客户端使用现有的 HTTP 转发端口。菜单只为匹配客户端配置的启动设置 Git SSH 入口。脚本核对监听进程和端口，经 HTTP CONNECT 建立到 GitHub 的隧道，再通过 `ProxyUseFdpass` 把已连接的套接字交给 OpenSSH。SSH 继续负责主机校验与账号认证。

## LaunchAgent 与失败路径

- `scripts/install.sh` 默认 `--no-start`，只安装 runtime、应用和 plist，不改变 launchd 中已有 job。
- 使用 `--start`，或随后执行 `bin/start-relay.sh --config <绝对路径>`，才会改变 relay job。`start-relay.sh` 对未加载的精确 plist 执行 bootstrap，已有健康 job 直接复用；已知异常的 relay 执行一次受控恢复。配置更新用 `--restart` 显式 kickstart。ChatGPT/Codex 仍运行时拒绝重启动作。未知 listener 一律拒绝，不会被杀掉。
- plist 的 `KeepAlive=true` 只维持 `relay.sh`；ChatGPT/Codex 没有 KeepAlive、自动循环重启或“看门狗”。
- `launch-codex-proxied.sh` 在正常启动时只要求 upstream/relay 与本机配置可用；较慢的 HTTPS/WebSocket 诊断移至手动 `--preflight`。启动后的进程与网络覆盖检查如不完整，仅告警并保留显式代理，不尝试 direct-launch fallback。
- postflight 无法确认覆盖时不会自动 TERM 或返回启动失败；可手动 `--verify-current` 诊断，真实直连问题仍需修复。
- `launch-codex-proxied.sh` 的 direct-launch fallback 仅指它不会在校验失败后主动再做一次普通启动；GUI/Chromium 等子进程是否遵守环境变量，仍需按业务验证。
- relay/upstream 不可用时保留 launcher 失败路径；不能仅凭主进程和 app-server 检查推断所有 GUI/Chromium 流量都经过 relay。

## TLS 与明文能力

mitmproxy 在 runtime 的 `mitmproxy/` 目录维护本地 CA。经过 interception 的 HTTPS 流量会在 relay 进程中以解密明文存在，然后重新建立到 upstream/目标的连接；因此 relay、CA 文件及其权限属于安全边界。项目不把 CA 注入系统钥匙串或系统信任库，官方 ChatGPT.app 也不被改包。

日志文件位于 runtime 的 `relay.log` 和 `launcher.log`。默认 relay 参数降低终端流量细节，但不能把 MITM 当作端到端加密或绝对的无明文系统；请按 [SECURITY.md](../SECURITY.md) 处理日志和凭据。

## `PASSTHROUGH_REGEX` 的精确语义

配置解析器只校验该值是有效的扩展正则；`bin/relay.sh` 在值非空时原样追加：

```text
--ignore-hosts <PASSTHROUGH_REGEX>
```

这采用 mitmproxy `ignore-hosts` 的主机匹配语义：匹配的主机跳过 TLS interception。它不是系统代理白名单，也不会触发 launcher 的 ChatGPT 直连回退；匹配后的具体转发方式由当前 mitmproxy mode 决定，本项目默认传入 upstream mode。空值则完全不传 `--ignore-hosts`。默认安装值 `.*:443$` 透传标准 TLS/WSS，并使用系统 CA；原有自定义正则配置保留兼容模式。

## Remote、图片与 Responses WebSocket

Remote 连接、图片上传/下载和其他业务链路必须在真实账号、工作区和网络中逐项验证。本仓库只验证本地 relay、HTTP(S) 探针和部分 WebSocket 可达性，不承诺 Remote 或图片功能。

launcher 的可验证对象主要是 ChatGPT 主进程和 Codex app-server 的环境，以及多轮采样到的已建立 TCP socket；它不检查 UDP/QUIC，也不枚举所有 GUI/Chromium helper。部分 GUI 或 Chromium 栈可能不继承或不遵守这些环境变量，因此图片、Remote 和其他业务流量必须做真实操作验证。

`5/5` 的记录只表示某一类 Responses WebSocket 重试现象；它不是全局成功率、Remote SLA 或图片修复保证。请参考 [官方 Remote 连接要求](https://learn.chatgpt.com/docs/remote-connections)，并把真实业务结果与 [docs/TROUBLESHOOTING.md](TROUBLESHOOTING.md) 中的 transport 诊断分开记录。

## 兼容性边界

目标是 macOS；当前验证环境为 macOS 26 arm64。Intel 和其他 macOS 版本目前没有项目级保证。迁移到不同架构或版本时，应重新执行安装器 dry-run、relay health、应用进程/socket 验证以及真实业务测试。

## 相关入口

- 安装：[`scripts/install.sh`](../scripts/install.sh)
- 启动 relay：[`bin/start-relay.sh`](../bin/start-relay.sh)
- 进程启动/状态：[`bin/launch-codex-proxied.sh`](../bin/launch-codex-proxied.sh)
- 健康检查：[`bin/proxy-health.sh`](../bin/proxy-health.sh)
- 网络审计：[`bin/openai-network-audit.sh`](../bin/openai-network-audit.sh)
- 卸载和 runtime 保留策略：[`scripts/uninstall.sh`](../scripts/uninstall.sh)、[RUNTIME.md](RUNTIME.md)
