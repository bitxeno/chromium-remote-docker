# chromium-remote-docker

在 Docker 容器里只运行 **Chromium + 预装的 [OpenCode Browse](https://opencode.ai/product/browse) 浏览器扩展 + Hyprland（无头输出）+ [TailRemote](https://github.com/LewisOrton/tailremote)**：

- 从局域网（LAN）里的浏览器通过 TailRemote 查看并远程操作容器里的 Chromium；
- **Browse CLI、relay（`browse serve` / `browse mcp`）和你的 agent（如 OpenCode）都运行在另一台电脑上**，也就是“控制端电脑”；
- 容器里的 Browse 扩展主动通过局域网连接控制端电脑上的 Browse relay（`ws://<控制端IP>:19988/extension`），agent 通过控制端的 Browse CLI 控制容器里的 Chromium；
- 镜像内**没有** `browse` CLI、relay、`mcp-bridge`、MCP HTTP 端点、Go 工具链或 Tailscale，只有 Chromium、扩展、Hyprland、TailRemote 和运行所需的最小依赖。

> **结论先行**：远程桌面部分有硬性前提——必须是带真实 GPU 的 **Linux x86_64 主机**（`/dev/dri` 下同时有 `card*` 和 `renderD*`），Docker Desktop for macOS/Windows 不可用。TailRemote Linux 主机端只支持 Arch/Omarchy + Hyprland，且只有硬件编码（VA-API / NVENC），没有软件编码器；Hyprland 合成器后端也需要真实 DRM 卡节点。
>
> 本项目只支持 **LAN 模式**：TailRemote 以 `--direct` 启动，监听 `0.0.0.0:7442`（token 鉴权），不引入 Tailscale。Browse relay 与扩展之间的 WebSocket 是**明文 `ws://`**（Browse 官方也明确警告不加密），只适合可信 LAN/VPN，详见下方安全说明与 [docs/RESEARCH.md](docs/RESEARCH.md)。

## 它是怎么工作的

```
控制端电脑（另一台电脑，或 Docker 宿主机本身）
┌──────────────────────────────────────────────────────────────┐
│ OpenCode / agent ──stdio MCP──▶ browse mcp                   │
│                                    │                         │
│                                    ▼                         │
│ browse serve（relay，监听 0.0.0.0:19988，明文 ws://）         │
│ browse pair（一次性 8 位配对码，10 分钟有效）                 │
└──────────────────────────────▲───────────────────────────────┘
                               │  扩展出站连接：
                               │ ws://<控制端IP>:19988/extension
                               │ （配对码 → 长期 token 认证）
                     Docker 容器（network_mode: host）
┌──────────────────────────────┴───────────────────────────────┐
│ Chromium（Wayland，加载 /opt/opencode-browse/extension 副本） │
│    │                                                         │
│    ▼                                                         │
│ Hyprland ── 无头输出 TAILREMOTE（1920x1080@60，可配置）       │
│    ▲                                                         │
│ TailRemote（--direct，0.0.0.0:7442，token 鉴权）              │
└────┼─────────────────────────────────────────────────────────┘
     │ HTTP(7442, token) + WebRTC 视频/输入（宿主机网络）
LAN 浏览器（Viewer URL）
```

- 容器基于 Arch Linux，装有 Hyprland、Chromium、seatd、Mesa/VA-API 驱动、官方 TailRemote 2.2.0 包，以及 OpenCode Browse 扩展 v0.5.1（`/opt/opencode-browse/extension`，已注入 manifest `key` 固定扩展 ID）。
- `entrypoint.sh` 以 root 校验 `/dev/dri` 与环境变量、启动 `seatd`，然后用 `setpriv` 降权到 uid 1000 执行 `session.sh`。
- `session.sh` 启动 Hyprland（Lua 配置默认禁用所有未命名/物理输出），创建名为 `TAILREMOTE` 的无头输出并设为 `TAILREMOTE_WIDTH x TAILREMOTE_HEIGHT @ TAILREMOTE_REFRESH`，然后把扩展复制到可写目录，启动 Chromium 守护进程（退出后 2 秒自动重启）和 TailRemote；后台循环在 `TAILREMOTE` 被删除时重建它，并持续禁用其他意外出现的输出。
- 容器使用 `network_mode: host`：TailRemote 的 HTTP 信令、WebRTC 媒体流直接走宿主机网络接口，也能让 WebRTC 拿到宿主机 LAN 地址作为直连候选；同时容器可以正常出站访问 LAN 上的控制端电脑。
- 容器与控制端之间**只需要容器主动出站到控制端的 TCP 19988**；Docker 宿主机/容器不需要对 LAN 暴露 Browse 端口。

### 扩展如何连接 relay（v0.5.1，协议版本 3）

以下行为来自对镜像内扩展源码与真实 relay 的核对/实测（详见 `docs/RESEARCH.md`）：

- 扩展后台是 MV3 service worker，连接 `ws://<host>:<port>/extension`；默认目标是 `127.0.0.1:19988`，扩展接受的 relay 端口为 `19988` 和 `19990-19997`。
- `browse serve` 默认只监听 `127.0.0.1:19988`；在控制端执行 `browse set hostname 0.0.0.0`（或 `browse install --remote`）后才会监听所有接口。**实测 relay 日志仍会写 `listening at http://127.0.0.1:19988`，但实际监听地址是 `0.0.0.0:19988`**，不要被日志误导。
- 首次连接需要一次性配对码（`browse pair` 输出，8 位 Crockford base32，10 分钟有效、只能用一次）。握手顺序为 `auth.challenge` → `auth.code`（配对码）→ `auth.token`（扩展用 ECDH 公钥包裹长期 token）→ `auth.response`。之后长期 token 保存在 Chromium profile 的扩展存储中，重启后自动重连，不需要再次输入配对码。
- 扩展的 `relay-pairing.json` 自动配对提示**只读取 `code` 和 `port`，不包含 host，并且只在目标为 `127.0.0.1` 时生效**；因此远程控制端首次必须在扩展 UI 中填写控制端地址与配对码，或对“控制端就是 Docker 宿主机”这一特殊情况使用下文的可选环境变量。
- 扩展 ID 固定为 `afeafocngkodbmaipcngoamamfmekgfo`，relay 只信任这个来源；`manifest.json` 里的 `key` 注入正是为了保证用 `--load-extension` 加载未打包扩展时 ID 不变。

### 扩展 ID 与 manifest key 注入

Browse 稳定版扩展 zip 是商店构建，manifest 里没有 `key` 字段。Chromium 用 `--load-extension` 加载未打包扩展时扩展 ID 默认由目录路径派生，而 relay 只信任固定 ID。因此：

- `opencode-browse/extension-manifest-key` 保存 Browse 源码 `public/manifest.json` 中的公钥；
- Dockerfile 下载并校验扩展 zip 后，先断言版本为 `0.5.1` 且原本没有 `key`，再注入公钥（并断言由公钥计算出的 ID 正好是 `afeafocngkodbmaipcngoamamfmekgfo`）；
- 源扩展目录 `/opt/opencode-browse/extension` 归 root 所有、只读；`session.sh` 每次启动把它复制到 `/home/chromium/.config/tailremote-container/extension`（归 uid 1000 所有），以便需要时写入 `relay-pairing.json` 并让 Chromium 读取。

## 前置条件（务必先读）

| 项目 | 要求 |
| --- | --- |
| Docker 宿主机 | **Linux**，x86_64（CI 只构建 `linux/amd64`） |
| GPU | Intel / AMD（VA-API）或 NVIDIA（NVENC + nvidia-container-toolkit）；`ls -l /dev/dri` 必须同时有 `card0`（或 `cardN`）和 `renderD128`（或 `renderD*`） |
| 设备映射 | `/dev/dri:/dev/dri`（**同时包含 card 和 render 节点**；只映射 `renderD*` 无法启动 Hyprland 0.57） |
| 不支持 | Docker Desktop for macOS / Windows、无 GPU 的 VPS、纯软件渲染环境 |
| 网络（远程控制端） | 容器能出站访问控制端电脑的 TCP `19988`；**控制端电脑防火墙放行来自 Docker 宿主机/LAN 的 TCP 19988**（仅限可信网段）。Docker 宿主机防火墙放行 `TAILREMOTE_PORT/tcp`（默认 7442）给查看画面的浏览器，并允许 WebRTC UDP 流量 |
| 网络（控制端 = Docker 宿主机） | `network_mode: host` 下容器内 `127.0.0.1` 就是宿主机 loopback；宿主机上的 relay 用默认 `127.0.0.1:19988` 即可，无需对 LAN 暴露 19988。注意 `TAILREMOTE_PORT` 与 relay 端口不能冲突 |
| 控制端电脑 | 安装与扩展协议兼容的 Browse CLI（本文验证/对应版本 **v0.5.1，协议版本 3**）；运行 `browse serve` 和 agent（OpenCode 等）；relay 同一时间只服务一个浏览器/profile 连接（关闭码 4004 表示已有另一个浏览器/profile 连接） |
| 端口占用 | Docker 宿主机上 `TAILREMOTE_PORT`（默认 7442）不能与宿主机上其他监听端口冲突；如果控制端就是宿主机且设置 `BROWSE_PAIRING_CODE`，relay 端口（默认 19988）也不能与 `TAILREMOTE_PORT` 相同。控制端电脑上 TCP 19988 不能被占用 |
| 磁盘/镜像 | 本地构建的 amd64 镜像约 **587 MB**（Chromium 约 423 MB + Hyprland/Mesa/VA-API 依赖 + 扩展约 600 KB；不含 Browse CLI/relay、Go、`mcp-bridge`、Tailscale） |

> **关于 DRM master 的重要提醒**：容器需要访问整套 `/dev/dri`，而 `seatd` 会对 card 节点尝试 `drm_set_master()`。推荐在**无头服务器 / 专用 GPU / 核显**上运行。如果宿主机桌面合成器正占用同一张卡，可能出现 DRM master 冲突，导致启动失败或干扰宿主机显示；这不是本项目在本地能验证的场景（见“已验证 / 未验证”）。

> **关于安全（必读）**：
>
> - TailRemote（7442）是**明文 HTTP + token**；拿到 token 就能看到并操作容器内桌面/Chromium。
> - 控制端的 Browse relay（19988）使用**明文 `ws://`**，没有 TLS；扩展以 `<all_urls>`、`debugger` 等权限运行在 Chromium 里。能访问或劫持这条连接的人可以控制标签页、导航、在页面中执行脚本，并接触该 Chromium profile 中的 Cookie/登录状态。配对码只用于首次换取长期 token；长期 token 保存在 `chromium-home` 卷的 Chromium profile 中。
> - 因此只应在**可信的局域网/VPN** 内使用：用防火墙把控制端 19988 限制为只允许 Docker 宿主机/受信网段访问，并限制 7442 的来源；不要把这两个端口暴露到公网。跨不可信网络请在 TailRemote 和 relay 前加 VPN/TLS 隧道（Browse relay 本身不提供 TLS）。
> - 容器内 Chromium 以 `--no-sandbox` 运行（容器环境通常无法启用其沙箱）；所有会话进程以普通用户 uid 1000 运行（entrypoint 降权、无新增特权、无继承 capability）。不要把本方案当成多租户隔离方案。

## 快速开始

### 1. 在 Docker 宿主机启动容器

```bash
cp .env.example .env
# 可选：修改 TAILREMOTE_TOKEN、TAILREMOTE_PORT、分辨率等
# 也可以设置 CHROMIUM_REMOTE_IMAGE=ghcr.io/<owner>/<repo>:latest 直接拉取预构建镜像

docker compose up -d --build
docker compose logs -f chromium-remote
```

日志里会出现 TailRemote 的 `Viewer URL` 和 `Auth Token`，以及类似：

```
[session] Preparing OpenCode Browse extension in /home/chromium/.config/tailremote-container/extension
[session] No Browse pairing hint; pair the extension from its settings UI (or set BROWSE_PAIRING_CODE)
[session] Starting Chromium (window 1920x1080, log: /home/chromium/.cache/tailremote-container/chromium.log)
[session] Starting TailRemote in LAN mode on 0.0.0.0:7442 (viewer URL and token are printed below)
```

在 LAN 内的浏览器打开 `Viewer URL` 即可看到 Chromium 并操作。如果日志里的 IP 不是你想用的地址（多网卡/虚拟网卡），把 URL 里的主机部分换成宿主机实际的 LAN IP，端口和 token 不变。

TailRemote token 优先级：环境变量 `TAILREMOTE_TOKEN` → 卷内持久化文件 `/home/chromium/.config/tailremote-container/token` → 首次启动随机生成（`openssl rand -hex 16`，权限 600）。环境变量覆盖时不会改写已持久化的文件。想换 token：删除卷内文件后重启，或设置环境变量，或 `docker compose down -v` 重置全部状态。

### 2. 在控制端电脑安装 Browse CLI 并启动 relay

控制端电脑是另一台能通过 LAN 访问的电脑（也可以就是 Docker 宿主机本身，见下文特殊情况）。安装与扩展 v0.5.1 协议兼容的 Browse CLI（官方安装方式如 npm 全局安装；请让 CLI 版本与扩展版本匹配，扩展 v0.5.1 使用协议版本 3）：

```bash
npm install -g @opencode/browse@0.5.1
browse --help
```

然后启动 relay 并生成一次性配对码：

```bash
# 终端 A（控制端）：让 relay 监听所有接口，然后前台运行
browse set hostname 0.0.0.0
browse serve

# 终端 B（控制端）：打印配对码并等待浏览器兑换（10 分钟内有效、只能用一次）
browse pair
# 输出类似：Pairing code: G0ZG-0XS8
# 成功配对后输出：✓ Paired Chromium on <host>
```

- `browse set hostname 0.0.0.0` 会把 hostname 配置写到控制端的 Browse 配置里（`~/.config/browse/config.json`）；也可以在控制端运行官方引导 `browse install --remote`（它会开放 relay、打印地址和配对码并配置 agent；该交互式引导未在本环境端到端验证，核心行为与手动步骤一致）。
- 确认控制端防火墙放行 TCP `19988`（仅可信 LAN 网段），并且 Docker 宿主机能访问 `http://<控制端IP>:19988/version`（可选探测；`/version` 返回 JSON 版本/协议信息）。
- 控制端上 `browse pair --list` 可以查看已配对浏览器；`browse pair --revoke <browser>` 可以解除配对。

### 3. 在容器内 Chromium 的扩展里完成首次配对

打开 TailRemote Viewer URL，在容器里的 Chromium 中操作扩展：

1. 全新 profile 首次启动时，扩展通常会自动打开 onboarding 页面：`chrome-extension://afeafocngkodbmaipcngoamamfmekgfo/onboarding.html?first-run`；之后可以点工具栏上的 OpenCode Browse 扩展图标或打开扩展选项页（`chrome-extension://afeafocngkodbmaipcngoamamfmekgfo/settings.html`）。
2. 在 onboarding 页脚点 **“Agent on another computer? Connect to it”**；或者在扩展设置页展开 **Advanced**（提示文字是 “Relay address, pairing code, diagnostics”），再点 **“Pair with a code”**。
3. 在 **Relay address** 填 `<控制端IP>:19988`（远程控制端不能填 `127.0.0.1`，端口 `19988` 要显式写出），在 **Pairing code** 填终端 B 里 `browse pair` 输出的 `XXXX-XXXX`，然后点 **Connect**。

配对成功后：

- 控制端 `browse pair` 会退出并显示 `✓ Paired Chromium on ...`；`browse status --json` / `browse pair --list` 可以看到已连接的浏览器（`origin` 应为 `chrome-extension://afeafocngkodbmaipcngoamamfmekgfo`，`protocolVersion: 3`）。
- relay 会把长期 token 发给扩展并保存在 Chromium profile 中；之后容器/Chromium 重启会自动重连，无需再次配对（已实测）。
- 控制端可以立即测试控制，例如 `browse tabs`、`browse navigate https://example.com`，或在 OpenCode 中通过下面配置的 `browse mcp` 使用。

**常见首次配对问题**：

- 配对码 10 分钟过期或已被使用：在控制端重新执行 `browse pair` 生成新码。
- 控制端 `browse pair` 一直等待：检查扩展里填写的地址/端口、控制端防火墙 19988、Docker 宿主机到控制端的路由，以及控制端是否真的监听在 `0.0.0.0:19988`。
- 配对成功过一次后如果删除了 `chromium-home` 卷（`docker compose down -v`）或重置了控制端 relay 状态，需要重新配对。

#### 特殊情况：控制端就是 Docker 宿主机

因为 compose 使用 `network_mode: host`，容器内的 `127.0.0.1` 就是 Docker 宿主机的 loopback。此时：

- 控制端可以保持默认 `browse set hostname 127.0.0.1`（或 `0.0.0.0`），运行 `browse serve`；
- 在扩展 UI 里用地址 `127.0.0.1:19988` + 配对码配对即可；或者使用下面的**可选自动配对提示**：

```bash
# 在 Docker 宿主机上运行 browse pair 生成一次性配对码（10 分钟内有效）
# 把码写进 .env（可带 -，entrypoint 会归一化为 8 位 Crockford 码）：
BROWSE_PAIRING_CODE=G0ZG-0XS8
# BROWSE_RELAY_PORT=19988
docker compose up -d --force-recreate chromium-remote
```

- 设置 `BROWSE_PAIRING_CODE` 后，`session.sh` 会把 `{"code":"<8位>","port":<BROWSE_RELAY_PORT>}` 写入扩展副本的 `relay-pairing.json`（权限 600）。扩展**只在连接 `127.0.0.1` 且端口为 `19988` 或 `19990-19997` 时**读取这个提示并自动配对。
- 这个提示**不能用于远程控制端**（扩展的 `relay-pairing.json` 不支持 host）。远程控制端请留空 `BROWSE_PAIRING_CODE`，按上面的 UI 配对步骤操作。
- 配对码是一次性的；配对完成后建议从 `.env` 移除该变量（否则每次重启都会写入旧的已花费配对码，虽然扩展会忽略已用过的码，但没有意义）。若设置了 `BROWSE_PAIRING_CODE`，entrypoint 会拒绝 `BROWSE_RELAY_PORT` 与 `TAILREMOTE_PORT` 相同。

### 4. 在控制端用 OpenCode（或任意 MCP 客户端）连接 Browse

控制端的 OpenCode 直接以 **local MCP（stdio）** 方式启动 `browse mcp`，`browse mcp` 再连接同一台电脑上的 relay（所以确保控制端 `browse serve` 正在运行；`browse install` 也可以把 agent 配置好）：

```bash
# 在控制端项目目录（加 --global 写入全局配置）
opencode mcp add browse -- browse mcp
```

生成的 OpenCode v2 配置（路径是 `mcp.servers.<name>`，不是 v1 的 `mcp.<name>`）：

```jsonc
{
  "$schema": "https://opencode.ai/config.json",
  "mcp": {
    "servers": {
      "browse": {
        "type": "local",
        "command": ["browse", "mcp"]
      }
    }
  }
}
```

也可以直接执行 Browse 用户工具调用（不走 MCP）：`browse tabs`、`browse navigate <url>`、`browse snapshot` 等；`browse tools` 可以列出全部工具。

**与旧拓扑的区别**：Browse 的 `browse mcp` 只支持 stdio，没有远程 relay/MCP HTTP 参数。因此当 agent 与 relay 位于同一台控制端电脑时，OpenCode 直接运行 local MCP 即可，不需要任何 HTTP MCP 端点、`mcp-bridge` 或 `MCP_TOKEN`；Docker 镜像也不再提供这些组件。

**OpenCode 兼容性说明**：`opencode mcp add browse -- browse mcp` 生成上述 local MCP 配置已在 OpenCode v2.2.2 上验证；控制端 `browse mcp` 的 stdio 会话也已实测能通过 relay 报告远程扩展 `connected: true`。但“OpenCode agent 在新拓扑下端到端驱动远程浏览器”尚未单独跑完整流程。另外 OpenCode v2.2.2 在冷启动时曾有 MCP 配置识别问题（上游 issue #54192 / #62902）；如果你在旧拓扑/remote MCP 或冷启动目录里遇到 `opencode mcp list --standalone` 返回 `No MCP servers configured`，可尝试启动常驻 `opencode serve` 后用 `opencode --server ... mcp list` 查询（旧拓扑 remote MCP 实测过的绕过方法，新 local MCP 场景未单独复测）。

## 使用 GitHub Actions 发布到 GHCR

工作流位于 [.github/workflows/publish.yml](.github/workflows/publish.yml)：

- 触发条件：push 到 `main`、推送 `v*` 标签、每周一自动重建（拉取 Arch 最新包）、手动 `workflow_dispatch`；PR 只构建不推送。
- 推送镜像名：`ghcr.io/<owner>/<repo>`（自动转为小写）。
- 标签：`latest`（默认分支）、分支名、`sha-<commit>`、`vX.Y.Z` / `X.Y`（tag 触发时）、PR 的 `pr-<n>`。
- 权限：`GITHUB_TOKEN` + `packages: write`，推送到 GHCR 无需额外 secret。
- OCI 描述标签为 Chromium + TailRemote + 预装 OpenCode Browse 扩展（扩展连接到另一台电脑上的 Browse relay）。

使用步骤：

1. 把仓库推到 GitHub（默认分支 `main`）。
2. 在 Actions 里等待 `Build and publish to GHCR` 成功（或手动触发一次）。
3. 首次发布后，到 GitHub 仓库右侧 **Packages** 或个人/组织 Packages 页面确认包可见性，以及包与仓库的关联权限（默认由本仓库的 `GITHUB_TOKEN` 发布）。
4. 在 Docker 宿主机上：

```bash
export CHROMIUM_REMOTE_IMAGE=ghcr.io/<owner>/<repo>:latest   # 写进 .env 也可以
docker compose pull
docker compose up -d
```

> compose 文件同时带有 `build:` 和 `image:`：默认镜像名是本地 `chromium-remote:local`，`up --build` 会本地构建；把 `CHROMIUM_REMOTE_IMAGE` 设为 GHCR 地址并 `docker compose pull` 后，`up -d` 直接使用拉取下来的镜像。

## 配置项

所有变量都可以写在 `.env` 里（参考 `.env.example`）。

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `CHROMIUM_REMOTE_IMAGE` | `chromium-remote:local` | compose 使用的镜像，可设为 GHCR 镜像 |
| `TAILREMOTE_PORT` | `7442` | TailRemote 对外监听端口（`0.0.0.0:7442`，TCP） |
| `TAILREMOTE_TOKEN` | 空 | 固定 TailRemote 访问 token；留空则自动生成并持久化 |
| `TAILREMOTE_WIDTH` | `1920` | `TAILREMOTE` 无头输出宽度（320–15360） |
| `TAILREMOTE_HEIGHT` | `1080` | 高度（200–8640） |
| `TAILREMOTE_REFRESH` | `60` | 刷新率（1–240） |
| `TAILREMOTE_SCALE` | `1` | 缩放（0.25–4） |
| `BROWSE_PAIRING_CODE` | 空 | **可选**，仅用于控制端为 Docker 宿主机 loopback 的自动配对提示：`browse pair` 生成的一次性配对码（8 位 Crockford，可带 `-`/空格/小写，entrypoint 会归一化并校验）。远程控制端留空，使用扩展 UI 配对 |
| `BROWSE_RELAY_PORT` | `19988` | 与 `BROWSE_PAIRING_CODE` 配套的 loopback relay 端口；**只能是扩展支持的 `19988` 或 `19990-19997`**；设置配对码时不能等于 `TAILREMOTE_PORT` |
| `AQ_DRM_DEVICES` | 空 | 多 GPU 时指定使用的 **card** 节点完整路径，如 `/dev/dri/card1`（不要写 `renderD*`） |
| `NVIDIA_VISIBLE_DEVICES` | `all` | 配合 `runtime: nvidia` 使用 |
| `NVIDIA_DRIVER_CAPABILITIES` | `all` | 同上 |
| `EXTRA_PACKAGES` | 空 | 构建期追加 Arch 包，例如 `EXTRA_PACKAGES="noto-fonts-cjk"`（CJK 字体） |
| `PACMAN_DISABLE_SANDBOX` | `0` | 仅当构建环境里 pacman 沙箱报错时设为 `1` |

修改显示参数或端口后需要重启容器（`docker compose up -d --force-recreate chromium-remote`）。已经启动后也可以通过 TailRemote 的界面调整模式；守护循环只保证 `TAILREMOTE` 存在，不会周期性重置你调整过的分辨率。

## NVIDIA GPU

镜像里没有预装 NVIDIA 驱动（驱动由宿主机注入）。需要宿主机安装 `nvidia-container-toolkit`，然后在 `docker-compose.yml` 中取消注释：

```yaml
    runtime: nvidia
```

并确认 `NVIDIA_VISIBLE_DEVICES` / `NVIDIA_DRIVER_CAPABILITIES` 已传入（compose 默认 `all`）。`session.sh` 在检测到 `/dev/nvidiactl` 时会为 Wayland/VA-API 设置常见默认值：`GBM_BACKEND=nvidia-drm`、`__GLX_VENDOR_LIBRARY_NAME=nvidia`、`LIBVA_DRIVER_NAME=nvidia`（你在环境里显式设置的值优先）。NVENC 由 TailRemote 使用。

## 数据与持久化

容器内所有运行时数据都在 `chromium-home` 卷（挂载到 `/home/chromium`）：

| 路径（卷内） | 内容 |
| --- | --- |
| `.config/chromium/` | Chromium 用户配置（持久登录状态、扩展状态等）；Browse 扩展的长期 token（`chrome.storage.local`）也保存在这里，删除后需要重新配对 |
| `.config/tailremote-container/token` | 自动生成的 TailRemote token（600） |
| `.config/tailremote-container/extension/` | 每次启动复制出来的可写扩展目录；仅当设置 `BROWSE_PAIRING_CODE` 时包含 `relay-pairing.json`（600，一次性配对提示） |
| `.cache/tailremote-container/` | 日志：`chromium.log`、`hyprland-stdout.log`、`chromium.pid` |

- 重置全部容器状态（会删除 Chromium 配置、登录态、已配对 token 和 TailRemote token）：`docker compose down -v`。之后需要重新在扩展 UI 里配对。
- 控制端电脑上的 relay 状态（relay token、配对码、已配对浏览器、扩展配对 token 等）由控制端上的 Browse CLI 管理；解除配对可在控制端执行 `browse pair --revoke <browser>`，或删除/重置控制端的 Browse 状态。

## 故障排查

- **报 `no usable DRM GPU found in /dev/dri`**：容器没有拿到 `card*` + `renderD*`。确认是 Linux 主机、`ls -l /dev/dri` 正常、compose 里保留了 `- /dev/dri:/dev/dri`；Docker Desktop（macOS/Windows）无法解决。
- **entrypoint 报端口/配对码错误**：`TAILREMOTE_PORT` 必须是 1–65535 的 TCP 端口；`BROWSE_RELAY_PORT` 只能是 `19988` 或 `19990-19997`；`BROWSE_PAIRING_CODE` 必须是 8 位 Crockford 配对码（不含 I/L/O/U）；同时设置 `BROWSE_PAIRING_CODE` 时 `BROWSE_RELAY_PORT` 不能等于 `TAILREMOTE_PORT`。按报错信息修改 `.env`。
- **扩展没有连上控制端 relay**：
  1. 控制端确认 `browse serve` 正在运行，并确认实际监听在所有接口：`browse set hostname 0.0.0.0` 后重启 `browse serve`，在控制端用 `ss -ltnp | grep 19988`（或从 Docker 宿主机 `curl http://<控制端IP>:19988/version`）检查；**不要只看 `browse serve` 日志里的 `127.0.0.1` 字样**，实测它即使监听 `0.0.0.0` 也会这样打印。
  2. 确认控制端防火墙放行 TCP `19988` 给 Docker 宿主机/可信 LAN；确认 Docker 宿主机到控制端路由正常。
  3. 确认扩展 UI 里填写的地址是 `<控制端IP>:19988`（带端口，远程时不能写 `127.0.0.1`），配对码是最近 10 分钟内 `browse pair` 生成且未使用的。
  4. 确认控制端 Browse CLI 与扩展版本协议匹配（扩展 0.5.1 = 协议 3；不匹配时 relay 会用关闭码 4003 拒绝）。
  5. 查看容器内 `/home/chromium/.cache/tailremote-container/chromium.log`，以及控制端 `browse status --json`、`browse pair --list`。扩展首次启动的 onboarding 页面（`onboarding.html?first-run`）是正常现象。
  6. 若曾被配置到错误地址或需要重配：在扩展设置里断开/清除连接后重新 `browse pair`，或 `docker compose down -v` 重置容器 profile 后重启并重新配对。
- **loopback 自动配对提示没生效**（控制端 = Docker 宿主机）：
  1. 只有目标为 `127.0.0.1` 且没有手动覆盖地址时扩展才会读取 `relay-pairing.json`；`BROWSE_PAIRING_CODE` 不能用于远程控制端。
  2. 确认 `BROWSE_RELAY_PORT` 是 `19988` 或 `19990-19997` 且不是 `TAILREMOTE_PORT`；确认 relay 真的监听在宿主机 `127.0.0.1:<port>`。
  3. 配对码必须在写入后 10 分钟内被 Chromium 兑换且只能使用一次；查看卷内 `/home/chromium/.config/tailremote-container/extension/relay-pairing.json`（权限 600）和 `session.log` 中的 `Browse pairing hint written for 127.0.0.1:...`。
  4. 如果之前已经配对过或旧码已花费，删除 `.env` 里的旧码，重新 `browse pair` 并在扩展 UI 配对或换新码重启容器。
- **relay 返回/关闭码 4004**：relay 同一时间只允许一个浏览器/profile 连接；关闭多余的 Chromium/容器实例或使用 `browse pair --revoke` 清理旧配对。4001 表示被更新的同 profile 连接替换；4007 表示用户主动断开。
- **控制端 `browse pair` 已成功但 `browse tabs` 为空**：确认 `browse pair --list` 里浏览器仍在连接状态；`browse status --json` 查看 `extension.connected` 与 `protocolCompatible`。
- **OpenCode / MCP 相关问题**：确认 OpenCode 运行在控制端电脑上（不是 Docker 宿主机/容器内），`browse serve` 正在控制端运行，配置是 `mcp.servers.browse` 且 `type: "local"`、`command: ["browse", "mcp"]`。新拓扑没有 LAN MCP 端点，也没有 `MCP_PORT`/`MCP_TOKEN`。OpenCode v2.2.2 冷启动识别问题可参考上文兼容性说明。
- **Hyprland 启动失败**：`docker compose logs chromium-remote` 会给出 Hyprland 日志末尾。常见原因：GPU 驱动不在容器里、宿主机合成器占着卡导致 DRM master 失败、多 GPU 选错卡（设置 `AQ_DRM_DEVICES=/dev/dri/cardN`）、NVIDIA 没加 `runtime: nvidia`。
- **进 Hyprland 查看状态**：

  ```bash
  docker compose exec chromium-remote bash -lc '
    export XDG_RUNTIME_DIR=/run/user/1000
    export HYPRLAND_INSTANCE_SIGNATURE=$(basename "$(ls -d /run/user/1000/hypr/* | head -1)")
    hyprctl monitors all'
  ```

- **浏览器打不开 Viewer URL**：确认浏览器与 Docker 宿主机在同一 LAN/VPN、宿主机防火墙放行 `TAILREMOTE_PORT/tcp`、URL 里的主机 IP 是宿主机可达的 LAN IP。可用 `curl -I http://<宿主机IP>:7442/` 检查 TCP 是否通。
- **页面能打开但黑屏/画面连不上**：TailRemote 只能硬件编码，且 WebRTC 媒体流走 UDP。先确认 GPU 编码驱动在容器内可用（Intel/AMD 依赖 `intel-media-driver` / `libva-intel-driver` / `mesa`，已预装；NVIDIA 依赖 nvidia-container-toolkit 注入的驱动库；可用 `EXTRA_PACKAGES=libva-utils` 构建后运行 `vainfo` 检查），再检查宿主机防火墙是否拦截了 host network 的 UDP 入站流量。
- **Chromium 卡死或异常**：`chromium-home` 卷里的 `/home/chromium/.cache/tailremote-container/chromium.log` 有 Chromium 日志；进程退出后会自动重启。

## 已验证 / 未验证（诚实说明）

这个仓库是在一台 **没有 `/dev/dri` 的 macOS Docker 沙箱**里开发的（Docker 服务端为 arm64，通过 binfmt 以 `linux/amd64` 运行），因此只能验证到“构建 + 启动链路 + 无 GPU 的真实 headless Chromium 扩展/远程 relay 集成”这一层：

**已验证**

- `docker build` 成功（`--platform linux/amd64`，`PACMAN_DISABLE_SANDBOX=1`）；TailRemote v2.2.0 包与 Browse 扩展 zip `browse-extension-0.5.1.zip` 的 SHA256 校验通过；最终镜像约 **587 MB**；镜像内不存在 `browse`、`mcp-bridge`、`go`、`tailscale`、`unzip` 命令。
- 镜像内版本与文件：TailRemote 2.2.0、Chromium 159.0.8154.107、Hyprland 0.57.2、jq 1.8.2；扩展 manifest 版本 `0.5.1`、已注入公钥、由公钥算出的扩展 ID 为 `afeafocngkodbmaipcngoamamfmekgfo`，`/opt/opencode-browse/extension` 归 root 所有、其他用户只读。
- `Hyprland --verify-config --config /etc/tailremote-container/hyprland.lua` 输出 `config ok`。
- entrypoint 校验 19 项全部通过：旧的 `MCP_PORT`/`MCP_TOKEN` 已被忽略且不再校验；非法/不支持的 `BROWSE_RELAY_PORT`（仅 19988、19990–19997 允许）、非法 `BROWSE_PAIRING_CODE`（长度、非法字母 I、含空格）、可带 `-`/小写的配对码归一化通过、设置配对码时 `TAILREMOTE_PORT == BROWSE_RELAY_PORT` 冲突被拒绝、不设配对码时同端口允许、非法 `TAILREMOTE_PORT`/宽高/scale、非 root 启动、无 `/dev/dri` 时的清晰报错。
- mock 行为测试（Python 模拟 Hyprland socket/`hyprctl`/`tailremote`/`chromium`，在 `chromium-remote:new` 上加装 Python 构建测试镜像）在 3 种配置下各 21 项断言全部通过，另有 TailRemote 退出停止会话的 3 项断言通过，共 66 项：覆盖 `--direct --token ... --port 7442 --headless` 启动参数、`TAILREMOTE` 模式/缩放、物理输出禁用与聚焦、守护循环重建 `TAILREMOTE` 与禁用 `FALLBACK`、Chromium 启动参数（含 `--load-extension=...` 与 `--disable-features=DisableLoadExtensionCommandLineSwitch`）与退出重启、扩展副本含注入 key 且属 uid 1000、不设置配对码时不写 `relay-pairing.json`、设置 `abcd-efgh` + 端口 19990 时写入权限 600 的 `{"code":"ABCDEFGH","port":19990}`、无 `mcp-token`、容器内没有 19988/19989 监听、没有 `browse`/`mcp-bridge` 子进程、未调用 tailscale、收到 SIGTERM 后退出码 0 且所有 mock 子进程清理完毕；TailRemote token 持久化/自定义 token 参数测试通过。
- **真实远程 relay 集成测试（跨容器网络，非 loopback）**：控制端容器用 Browse CLI 0.5.1（仅测试时使用旧镜像，镜像本身不在新镜像内）运行 `browse set hostname 0.0.0.0` + `browse serve` + `browse pair`；浏览器容器用新镜像，headless Chromium 159 加载镜像内扩展；通过 Chrome DevTools Protocol 向扩展 service worker 写入与扩展 UI 等价的配置（`agentRelayAddress: "relay:19988"`、一次性配对码）模拟 UI 保存。结果：
  - relay 确认监听 `0.0.0.0:19988`（尽管日志写 127.0.0.1）；扩展成功配对，`origin: chrome-extension://afeafocngkodbmaipcngoamamfmekgfo`、`protocolVersion: 3`、`version: 0.5.1`、`browserConnected: true`；`browse pair` 输出 `✓ Paired Chromium on ...`；
  - 从控制端通过 relay 执行 `browse navigate https://example.com` 成功打开真实标签页（返回 `tab`、标题 `Example Domain`、状态 200），`browse tabs` 能列出该标签页；
  - 控制端直接运行 `browse mcp` 的 stdio 会话（`initialize` + `tools/call status`）返回 `connected: true`；
  - 重启浏览器容器（同一 Chromium profile）后无需再次配对，自动凭已保存 token 重连成功（`connected: true`、协议 3）。
- **loopback 自动配对提示实测**：在新镜像容器内临时挂载 Browse CLI 0.5.1 作为 relay（仅测试用，不在镜像中），按 `session.sh` 相同格式写入权限 600 的 `relay-pairing.json`，headless Chromium 159 加载镜像内扩展后自动配对成功（扩展 ID、协议 3、版本 0.5.1 一致）。
- OpenCode v2.2.2（宿主机）上验证 `opencode mcp add browse -- browse mcp` 生成的 local MCP 配置结构（`mcp.servers.browse`、`type: "local"`、`command: ["browse","mcp"]`）。
- `bash -n entrypoint.sh session.sh` 通过；`docker compose config` 解析成功（只包含 TailRemote、`BROWSE_PAIRING_CODE`/`BROWSE_RELAY_PORT` 等变量，无 MCP 变量）；compose 与工作流 YAML 用 PyYAML 解析通过（本机无 actionlint）。

**未验证（需要真实 Linux GPU 主机 / 真实控制端环境做首次端到端验证）**

- 真实 GPU 上 Hyprland 通过 seatd 打开 `/dev/dri/card*` 并启动、创建 `TAILREMOTE` 无头输出并切换模式/缩放、禁用物理输出的实际效果。
- 宿主机桌面合成器占用同一张 GPU 时的 DRM master 冲突表现（以及 `/dev/dri` 全量映射对宿主机的影响）。
- TailRemote 在容器内通过 VA-API / NVENC 实际编码、WebRTC 视频传输、鼠标键盘输入注入、浏览器端完整远程操作。
- 扩展在**真实 Wayland/Hyprland + GPU Chromium** 会话中的 UI 首次配对点击流程（远程 relay 的协议配对已用 headless Chromium + CDP 模拟 UI 保存的存储配置验证，但未真实点击 onboarding/设置页表单；loopback 提示路径已在 headless Chromium 验证）。
- 从真实另一台 LAN 机器跨宿主机防火墙的容器出站连接/控制端 19988 入站规则，以及宿主机防火墙对 host network 下 TailRemote/WebRTC UDP 流量的实际影响。
- 新拓扑下 OpenCode agent 端到端驱动远程浏览器（已验证 local MCP 配置生成、控制端 `browse mcp` stdio 会话能连上远程扩展）；`browse install --remote` 的完整交互流程；npm 全局安装 Browse CLI 到远程控制端的完整操作。
- 通过 compose 命名卷 `chromium-home` 重启/重建容器后的重新连接（重启同一浏览器容器已验证；卷持久化与 profile 位置一致）。
- GitHub Actions 工作流在 GitHub 上的实际运行（本地只校验了 YAML 语法）。
- NVIDIA、多 GPU、非 1920x1080 分辨率/缩放的实机表现；OpenCode 以外的 MCP 客户端。

## 目录结构

```
.
├── Dockerfile                          # Arch + Hyprland + Chromium + TailRemote + Browse 扩展（无 CLI/relay/MCP bridge）
├── docker-compose.yml                  # LAN 模式（host 网络 + TailRemote + 扩展出站连接控制端 relay）
├── .env.example
├── .dockerignore / .gitignore
├── .github/workflows/publish.yml       # 构建并推送 GHCR
├── opencode-browse/
│   └── extension-manifest-key          # 注入扩展 manifest 的公钥（固定扩展 ID）
├── rootfs/
│   ├── etc/tailremote-container/hyprland.lua
│   └── usr/local/bin/
│       ├── entrypoint.sh               # root：校验、seatd、降权
│       └── session.sh                  # uid 1000：Hyprland + 扩展准备 + Chromium + TailRemote
└── docs/RESEARCH.md                    # 调研记录、源码依据、设计取舍与未决问题
```

## 升级 TailRemote 和 OpenCode Browse 扩展

`Dockerfile` 里的 ARG 是唯一来源（GitHub Actions 直接使用 Dockerfile 默认值）：

- TailRemote：`TAILREMOTE_VERSION`、`TAILREMOTE_SHA256`
- OpenCode Browse 扩展：`BROWSE_VERSION`、`BROWSE_EXTENSION_SHA256`

升级 Browse 扩展时还需要：

- 同步升级控制端电脑上的 Browse CLI，确保 CLI 与扩展的协议版本兼容（扩展 0.5.1 是协议版本 3；版本不兼容时 relay 会用关闭码 4003 拒绝）。
- 检查扩展 manifest 与公钥：Dockerfile 会断言扩展版本等于 `BROWSE_VERSION`、扩展 zip 的 manifest 原本没有 `key`、`opencode-browse/extension-manifest-key` 计算出的扩展 ID 等于 `afeafocngkodbmaipcngoamamfmekgfo`（以及 relay 信任的 ID 是否变化）。如果新版本扩展已经自带 `key` 或更换了公钥/信任 ID，需要同步调整 `opencode-browse/extension-manifest-key` 和 Dockerfile 中的断言。
- 重新确认新版本扩展的配对机制、自动配对提示是否仍只支持 `127.0.0.1` 与固定端口列表；若扩展支持远程 host 提示或协议变化，再相应更新 `session.sh` 与文档。
- 升级后重新做 headless 远程 relay 配对/控制测试。
