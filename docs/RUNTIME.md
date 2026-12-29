# Runtime 文件与生命周期

English summary: Installation creates a user-scoped runtime, a local relay LaunchAgent plist, and a launcher app. Default uninstall removes executable runtime pieces but retains config, mitmproxy state, and logs; `--purge-runtime --yes` is the explicit destructive option.

## 菜单栏与双机配置

`~/Applications/Codex Proxy.app` 包含 Swift 可执行文件、连接采样器、跨机转发程序、启动器和支持库。现有 launchd 作业继续使用受管运行目录，命令行入口也保留。面板从本机配置读取路径，无需访问源代码仓库。更新启动器不会改变已运行应用的权限归属。正常退出应用并从面板重新启动后，新方式才会生效。

单机使用 `config/codex-proxy.conf`。已经部署跨机转发的用户可在同一目录放置仅当前用户可读写的 `route.json`。两台机器分别设置，不把该文件放进 Git。升级工具匹配现有作业，不会创建新的跨机监听。

| 字段 | 含义 |
| --- | --- |
| `role` | `gateway` 在网关转给本机代理，`client` 在客户端转给网关 |
| `name`、`peer` | 本机与对端在面板中的名称 |
| `client`、`server` | 两端的 Tailscale IPv4 地址 |
| `linkPort`、`upnetPort` | 跨机端口和网关代理端口，整数。客户端的本机上游指向前者，网关的本机上游指向后者 |
| `label`、`folder` | 已有用户代理作业名和 Application Support 下的转发子目录名 |
| `jobRole` | 兼容已有启动参数和日志前缀。省略时与 `role` 相同 |
| `legacyLabel`、`legacyPort` | 可选的旧中继作业名与端口，仅在匹配进程确实监听时统计 |

双机作业使用系统 Python 3，以 `-I -B` 执行转发目录中的 `link.py` 并传入角色参数。原有日志每分钟更新，显示自上次转发进程启动以来的上传和下载总量。菜单更新后，已运行的服务在下一次自然启动时读取新版程序。手动清空运行目录前先处置依赖此配置的双机作业。

菜单启动的 ChatGPT 在跨机客户端模式下，可通过同一链路访问 GitHub SSH 的 22 和 443 端口。配置文件中的 `linkPort` 须与启动时的回环 HTTP 上游一致。转发进程不可用时，GitHub SSH 连接会失败。其他 SSH 主机和独立终端沿用原设置。

### 更新和回退

`scripts/upgrade-menu.py` 用于本地可信构建。它核对应用标识、签名、原有文件所有权、角色和作业路径。更新前会备份旧应用和变化的脚本，失败时自动恢复已替换文件。备份位于 `~/Library/Application Support/Codex Proxy Backups/` 的时间戳子目录。可手动退出菜单后把 `menu.previous` 恢复到原应用位置，`shortcut.previous` 对应旧的 Antigravity 快捷入口。按需将同一备份中的启动脚本放回运行目录的 `bin`、库文件放回 `lib`、`link.py` 放回转发目录。跨版本回退应从最近一份备份开始，保留现有私有配置。

## 默认路径

动态 launcher 要求安装使用 HOME 派生的固定 runtime 根目录：

```text
~/Library/Application Support/Codex Proxy/
```

应用和 LaunchAgent plist 默认分别为：

```text
~/Applications/Codex Proxy.app
~/Library/LaunchAgents/io.github.kumaxs.codex-proxy-relay.plist
```

安装器传入其他 `--home` 会被拒绝；卸载器的 `--home` 也只用于精确指定当前用户 HOME 所对应的既有 runtime，manifest 中的应用和 plist 仍必须匹配当前用户默认位置。相关操作会拒绝 root、危险 symlink 或不安全的 owner/mode 路径。

安装、重装或卸载前必须先退出 ChatGPT/Codex 与 `Codex Proxy.app`。脚本会在生命周期变更前后检查相关 bundle 进程；发现仍在运行时只会拒绝操作，不会替用户发送 TERM。

## 安装产生的内容

`/bin/zsh scripts/install.sh --upstream-url <URL> --mitmdump <PATH>` 会：

1. 校验无凭据的 HTTP(S) upstream、loopback 监听、ChatGPT/Codex 路径和 mitmdump 可执行文件；
2. 在 runtime 下复制 `bin/`、`lib/` 和配置模板；
3. 写入 `config/codex-proxy.conf`，包含 `UPSTREAM_PROXY_URL`、`LISTEN_HOST`、`LISTEN_PORT`、`MITMDUMP_PATH`、`CHATGPT_APP_PATH`、`PASSTHROUGH_REGEX`；
4. 构建 `Codex Proxy.app` 并安装图标；
5. 写入 relay plist 和 `.codex-proxy-manifest`；
6. 把本说明复制为 runtime 根目录的 `RUNTIME.md`，让默认卸载后仍有现场说明；
7. 默认保持 launchd 不变（`--no-start`）。只有传入 `--start` 才会在安装事务中 bootstrap 新 job。

relay 第一次启动时会在 `mitmproxy/` 下创建或使用 mitmproxy CA 状态，通常包括：

```text
mitmproxy/mitmproxy-ca-cert.pem
```

该 CA 能让 launcher 为本次 ChatGPT/Codex 进程验证 relay 重签发的 TLS；它不会被写入系统钥匙串或系统 CA store。relay 进程能看到经过 interception 的解密明文，请把整个目录当作敏感数据。

## 运行时文件

| 路径 | 作用 | 敏感性 |
| --- | --- | --- |
| `config/codex-proxy.conf` | relay/upstream 和 ChatGPT 路径配置 | 可能暴露内部主机、目录和策略；不得写凭据 |
| `bin/` | relay、launcher、health、audit 等已安装脚本 | 可执行代码 |
| `lib/` | 配置解析库 | 与 `bin/` 一起由安装器管理 |
| `mitmproxy/` | CA、mitmproxy 运行状态 | 高敏感；不要共享 CA |
| `relay.log` | LaunchAgent 标准输出/错误 | 可能包含错误上下文和主机信息 |
| `launcher.log`、`launcher.log.1`… | launcher 输出和轮转日志 | 可能包含进程/错误信息 |
| `RUNTIME.md` | 安装时复制的生命周期、保留和清理说明 | 可公开阅读，不应写入秘密 |
| `.codex-proxy-manifest` | 卸载器校验安装目标 | 用于生命周期管理 |

安装器会尽量使用用户私有权限；不要把 runtime 放到共享目录，不要把日志上传到公开 issue。`PASSTHROUGH_REGEX` 是传给 mitmproxy `--ignore-hosts` 的正则，不是系统级绕过开关。

## LaunchAgent 生命周期

plist label 是 `io.github.kumaxs.codex-proxy-relay`，默认包含 `RunAtLoad=true`、`KeepAlive=true`、后台进程类型和 runtime `relay.log` 路径。

- `--no-start`：安装后 plist 已写入，但不 bootstrap/kickstart；
- `--start`：安装事务完成后 bootstrap 新 job；
- `bin/start-relay.sh --config <CONFIG>`：未加载时 bootstrap，已有且健康的 relay 直接复用；已知服务异常时受控恢复。修改配置后用 `--restart` 显式重启应用配置；未知 listener 会被拒绝。ChatGPT/Codex 仍运行时不会执行重启动作；验证唯一 listener、launchd PID 和本地健康状态；
- relay 可由 launchd KeepAlive 拉起；ChatGPT/Codex 不受该 KeepAlive 影响；
- `scripts/uninstall.sh` 会先 bootout relay job，再移除目标文件。

## 进程环境

只有 `bin/launch-codex-proxied.sh --launch-and-verify`（或菜单中 ChatGPT 启动按钮触发的同一路径）为 ChatGPT/Codex 设置 loopback HTTP(S) proxy、runtime CA 和 `NO_PROXY=localhost,127.0.0.1,::1`。它会移除 `ALL_PROXY`、SOCKS/WS/FTP 及常见 Git/npm 代理覆盖变量，验证 ChatGPT 主进程与 Codex app-server 的环境并采样已建立的 TCP socket，在验证失败时拒绝主动另行普通启动。该检查不覆盖 UDP/QUIC 或所有 GUI/Chromium helper；图片和 Remote 必须业务实测。

这组环境变量不会持久化为系统代理；退出或不使用 launcher 时，官方 ChatGPT.app 仍按自己的普通启动环境运行。项目不会改写官方应用包。

## 更新后的恢复提示

启动器随本次 ChatGPT 进程等待，应用运行期间不轮询。现代版本退出约 2、6、14、30 和 60 秒后检查构建号。若发现升级后由系统重新打开的 ChatGPT 缺少代理参数，启动器至多询问一次。点「稍后」或十分钟未响应，保留当前会话。点「通过代理重启」后，如果当前进程已更换、必要的本地代理检查失败或应用拒绝退出，恢复流程停止。此流程不发送强制终止信号，不新增 LaunchAgent 或状态文件。

## 卸载策略

默认卸载：

```bash
RUNTIME="$HOME/Library/Application Support/Codex Proxy"
/bin/zsh scripts/uninstall.sh --home "$RUNTIME"
```

脚本会 bootout relay，然后删除：

- runtime `bin/`；
- runtime `lib/`；
- `.codex-proxy-manifest`；
- `~/Applications/Codex Proxy.app`；
- relay LaunchAgent plist。

默认会保留：

- `RUNTIME.md`（runtime 根目录的现场说明）；
- `config/`（包括配置文件）；
- `mitmproxy/`（包括 CA 和 mitmproxy 状态）；
- `relay.log`、`launcher.log` 及轮转日志。

需要彻底清理 runtime 时，必须显式确认：

```bash
/bin/zsh scripts/uninstall.sh --home "$RUNTIME" --purge-runtime --yes
```

此模式会移除 runtime 根目录及其保留文件，同时移除应用和 plist。`--purge-runtime` 没有 `--yes` 会被拒绝；这是为了避免误删可用于审计和复现的 CA、配置与日志。

## 清理现场

测试和构建产生的临时目录应在任务完成后删除。仓库中的 `.gitignore` 已忽略 runtime、日志、证书和本地配置；如果为了复现必须保留某个文件，请在同一目录写明用途、来源、敏感性和清理方式的 README，并确认其中没有凭据或 CA 私钥。

## Page realtime companion

Modern builds launch the official ChatGPT executable directly with the configured Chromium upstream and CLI relay. They do not run the Page companion, inspect renderer asset fingerprints, or require a version allowlist. Only the historical build 12776 uses `bin/pages-realtime-proxy.py` with the Python runtime beside `MITMDUMP_PATH`; its private CDP pipe and status files remain scoped to that application process. Page document opening, editing and synchronization are checked separately from launcher readiness.
