# 调研记录：chromium-remote-docker 的可行性、取舍与依据

日期：2026-12-18（已按最终确认的拓扑重构）  
目标：构建一个尽量精简的 Docker 镜像，只内置 Chromium、**预装的 OpenCode Browse 浏览器扩展**、无头 Hyprland 和 [TailRemote](https://github.com/LewisOrton/tailremote)。Browse CLI、relay（`browse serve` / `browse mcp`）、配对流程和 agent（如 OpenCode）都运行在**另一台电脑（控制端）**上，容器内扩展主动通过 LAN 连接控制端 relay。同时保留 LAN 浏览器通过 TailRemote 查看并远程操作容器内 Chromium 的能力，并由 GitHub Actions 发布到 GHCR。最初需求中的 “gchi” 按 `ghcr.io` 理解。

> 历史说明：仓库最初实现的是“容器内自带 Browse CLI + loopback relay + Go `mcp-bridge` + LAN HTTP MCP 端点”的旧拓扑，并做过完整测试；用户随后确认改为现在的“镜像只保留 Chromium + 扩展”拓扑。旧 `mcp-bridge/` 目录、Browse CLI 安装和 `MCP_*` 配置已从仓库/镜像移除，旧测试脚本也不再使用，本文档已按新拓扑重写。

---

## 1. 结论摘要

| 问题 | 结论 |
| --- | --- |
| 能否在容器里跑 Chromium + TailRemote 并用浏览器远程控制？ | **可以**，前提是 Linux 主机 + 真实 GPU + `/dev/dri`（card + render 节点）。 |
| 宿主机需要什么？ | Linux x86_64、Intel/AMD（VA-API）或 NVIDIA（NVENC + nvidia-container-toolkit）、`/dev/dri/card*` 与 `/dev/dri/renderD*`。Docker Desktop for macOS/Windows 不行。 |
| 为什么不能纯软件 / 无 GPU？ | TailRemote Linux 主机端只支持 Omarchy（Arch + Hyprland），且编码器只有 VA-API 与 NVENC，没有软件编码器；Hyprland/Aquamarine 也需要真实 DRM 设备。 |
| 为什么不能只映射 `renderD128`？ | Hyprland 0.57.2 + Aquamarine 0.16.0 的 DRM 后端只枚举 `/dev/dri/card[0-9]*`，且其 GBM 分配器必须有一个 DRM/Wayland 后端。只有 render 节点时启动会失败，必须同时映射 card 和 render 节点。 |
| 网络模式？ | **只做 LAN 模式**（TailRemote `--direct`）：监听 `0.0.0.0:7442`，token 鉴权，`network_mode: host`，不需要 Tailscale。明文 HTTP，仅适用于可信 LAN/VPN 或前置 TLS 代理。 |
| 容器里的 Browse 方案？ | 镜像只固定扩展 v0.5.1（注入公钥固定扩展 ID `afeafocngkodbmaipcngoamamfmekgfo`）；没有 Browse CLI、relay、MCP bridge 或 MCP HTTP 端点。扩展通过 `ws://<控制端IP>:19988/extension` 主动连接控制端 relay。 |
| 首次如何配对？ | 控制端 `browse pair` 生成一次性 8 位配对码（10 分钟有效）；在 TailRemote 中打开容器 Chromium 的扩展 onboarding/设置 UI，填入控制端地址和配对码。远程控制端没有自动提示文件机制（`relay-pairing.json` 只支持 `127.0.0.1`）；仅当控制端就是 Docker 宿主机 loopback 时，可用可选 `BROWSE_PAIRING_CODE` 环境变量写入自动配对提示。 |
| agent 如何控制浏览器？ | agent 与 relay 位于同一台控制端电脑，OpenCode 直接配置 local MCP（`browse mcp`，stdio）即可；不需要远程 MCP/HTTP 端点。已实测跨容器远程配对、`browse navigate`/`browse tabs` 控制与 `browse mcp` 的 `status` 返回 `connected: true`。 |
| 镜像是否“最小”？ | 在满足功能的前提下尽量精简：仅安装必要软件包，无 Tailscale、无系统桌面、无 Go 工具链、无 `unzip`（构建时安装后移除）、无 Browse CLI。本地 amd64 测试镜像仍约 **587 MB**（Chromium 约 423 MB + Hyprland/Mesa/VA-API 依赖），不能算几十 MB 的小镜像。 |

---

## 2. 候选方案评估

### 2.1 方案 A：Xvfb / Xorg + Chromium + VNC/noVNC（否决）

- 与 TailRemote 无关：用户明确要求使用 TailRemote。
- TailRemote Linux 主机端 `tailremote up` 直接调用 `hyprctl` 枚举/创建显示、抓取 Hyprland 输出并注入输入，不支持 X11/Xvfb。
- 即使自己加 VNC，也没有 TailRemote 的 WebRTC 传输、剪贴板和输入模型。

### 2.2 方案 B：Hyprland 原生 Wayland + 官方 TailRemote 包（采用）

- TailRemote 面向 Omarchy（Arch Linux + Hyprland）发布官方 Arch 包 `tailremote-2.2.0-1-x86_64.pkg.tar.zst`，可直接安装。
- Arch 基础镜像能直接拿到当前版本的 Hyprland（0.57.2）与 Chromium（159）。
- 容器只需要提供“能启动的 Hyprland + 一个名为 `TAILREMOTE` 的无头输出 + Chromium（含扩展）”，其余交给 TailRemote。

### 2.3 为什么是 Arch Linux 基础镜像

- TailRemote 官方包是 Arch 包，依赖名（`wayland`、`libpipewire`、`wl-clipboard`、`curl`、`openssl` 等）与 Omarchy 生态一致。
- 相比 Ubuntu/Debian 需要自己编译 TailRemote 或找第三方 Hyprland 包，Arch 是阻力最小、最贴近上游支持范围的路径。
- 代价是镜像需要跟随 Arch 滚动更新；GitHub Actions 增加了每周定时构建，以便自动带上 Chromium/Hyprland 的安全更新。

---

## 3. 关键发现：DRM 要求（决定了 GPU 映射方式）

最初的想法是只映射 `/dev/dri/renderD128`（render node），这样对宿主机桌面最“无侵入”。查阅 Hyprland `v0.57.2` 和 aquamarine `v0.16.0` 源码后确认**不可行**：

1. **Aquamarine 只枚举 card 节点**  
   `aquamarine/src/backend/Session.cpp` 的 `enumDRMCards()` 使用 udev 枚举，但只接受 sysname 形如 `card[0-9]*` 的设备；`renderD*` 只通过 `resolveMatchingRenderNode()` 关联到某个 card 设备。只映射 render 节点时设备列表为空。
2. **Headless 后端不能单独承担渲染**  
   Aquamarine 的 `Headless` 后端 `drmFD() == -1`；`CBackend::start()` 的 GBM 分配器需要一个 DRM（或嵌套 Wayland）后端。`CBackend::create()` 在没有可用 DRM 设备时直接抛异常（本地伪造 DRM 节点运行时，Hyprland 正是在此处失败：`terminate called after throwing an instance of 'std::runtime_error' what(): CBackend::create() failed!`）。
3. **`AQ_NO_KMS_REQUIREMENT=1` 的适用范围有限**  
   在 `Session.cpp` 中该环境变量只让 `openIfKMS()` 跳过 `supportsKMS()` 检查，用于 connector-less / vGPU 之类的设备，**不会**让空设备列表变得可用，也不能替代 card 节点。
4. **Hyprland 0.57.2 没有自动创建命名无头输出的行为**  
   上游讨论/PR #13616 提到的自动 `HEADLESS-0` 并不在该版本里。没有可用输出时 Hyprland 会自行创建一个 `FALLBACK` 输出（约 2 秒后），但名字不是 TailRemote 需要的 `TAILREMOTE`。

### 采用的 GPU/DRM 设计

参考经过验证的同类项目 `remominor/omarchy-docker`，采用以下模式：

- compose 映射整个 `/dev/dri:/dev/dri`（card + render 都在）。
- `AQ_NO_KMS_REQUIREMENT=1`（允许打开无 KMS 的 DRM 设备，对普通显卡无副作用）。
- `hyprland.lua` 先写 `hl.monitor({ output = "", disabled = true })`，再写 `TAILREMOTE` 的显式规则（模式/位置/缩放）。`MonitorRuleManager::get()` 按规则逆序匹配，因此 `TAILREMOTE` 会命中自己的规则，其余所有输出（物理接口、`FALLBACK`、其他未命名无头输出）默认禁用。
- Hyprland IPC socket 就绪后立即执行 `hyprctl output create headless TAILREMOTE`，轮询确认它达到请求的模式和缩放（必要时用 `hyprctl eval "hl.monitor({...})"` 兜底），然后禁用所有其他仍启用的输出，并把焦点放到 `TAILREMOTE`。
- 后台守护循环（每 2 秒）：若 `TAILREMOTE` 从 `hyprctl -j monitors all` 中消失就重建；若出现其他已启用输出就禁用。**不会**每个周期重设分辨率/缩放，因此通过 TailRemote 界面调整的模式可以保留。

### DRM master 风险与建议

- `seatd` 打开 card 节点时会尝试 `drm_set_master()`。如果宿主机桌面合成器正持有该卡的 master，这一步会失败（seatd 记录错误后继续运行）。由于所有物理输出都被规则禁用，Hyprland 理论上不会对物理接口做 modeset，但这是基于源码和同类项目的推断，**没有在真实双占用环境验证过**，仍可能启动失败或影响宿主机显示。
- 因此推荐：在无头服务器（Unraid、家用服务器、带核显的迷你主机等）或专用 GPU 上运行；不要让宿主桌面和容器共用同一张正在输出画面的显卡。
- 多 GPU 主机可用 `AQ_DRM_DEVICES=/dev/dri/cardN` 指定卡。注意 Aquamarine 解析该变量时会把每一项与 card 设备路径做 canonical 匹配（`DRM.cpp`），所以必须写 **card 节点完整路径**（如 `/dev/dri/card1`），写 `renderD*` 不会被匹配。该变量若显式设为空字符串，Aquamarine 会得到空设备列表，因此 `session.sh` 在变量为空时会 `unset` 它。

---

## 4. TailRemote 行为要点（源码依据）

仓库：`LewisOrton/tailremote`，版本 `v2.2.0`（调研时最新源码提交 `ad11d54`，2026-12-18）。

文件参考：`linux/src/main.c`、`linux/src/host/tr_host.c`、`linux/src/host/tr_host_sessions.c`、`linux/src/capture/tr_capture_displays.c`、`linux/src/tr_tailscale.c`。

### 4.1 CLI 与启动流程

- `tailremote up [--port N] [--https-port N] [--headless] [--direct] [--token T] [--no-serve] [--allow-local]`
- 本地 HTTP 默认 `127.0.0.1:7442`；`--https-port` 默认 `7443`。
- `--headless`：**仅当没有任何启用的显示时**才调用 `tr_capture_ensure_headless()` 创建 `TAILREMOTE`。我们在启动 TailRemote 之前已经创建并配置好 `TAILREMOTE`，所以不会触发它的自动创建逻辑，也不会进入它的“动态无头输出”路径（该路径在空闲时会调用 `tr_capture_remove_headless()` 删除输出）。守护循环仍会兜底处理输出被删除的情况。
- TailRemote 对名为 `TAILREMOTE` 的输出有专门处理（`disp.headless = (strcmp(mon_name, "TAILREMOTE") == 0)`），包括无头输出的光标处理等；因此输出名称必须精确为 `TAILREMOTE`。
- LAN 模式使用 `--direct`（源码中 `cfg.direct_mode = true`，帮助文本为 “Direct Network mode (0.0.0.0 + session token auth)”）：
  - 监听 `0.0.0.0:<port>`（`tr_host_http.c` 中 `hcfg.bind_addr = host->cfg.direct_mode ? "0.0.0.0" : "127.0.0.1"`），输出基于 token 的分享 URL（`http://<ip>:<port>/?token=<token>`；6 位 Crockford 短 token 才使用 `/t/<token>` 形式），并在 stdout 打印 `Viewer URL` 与 `Auth Token`。
  - 不调用 `tailscale status/serve`，启动时也不依赖本机存在 `tailscale` 命令；TailRemote 包把 `tailscale` 列为可选依赖，因此镜像不安装它。
  - WebRTC 的 `tailscale_only` 标记在 direct 模式下为 0（`tr_host_media.c`），允许使用普通 LAN 地址作为候选。
  - 未传 `--token` 时 TailRemote 会自己生成随机 token，但我们选择把 token 持久化在 `$HOME/.config/tailremote-container/token`（权限 600）并在启动时显式传入，这样重启后 URL 不变。
- 最初版本还实现过 Tailscale sidecar 模式（内核网络 + `tailscale serve` HTTPS）；按后续需求“只需要支持 LAN 模式”已完整移除。

### 4.2 启动与画面来源

- TailRemote 通过 `hyprctl -j monitors` 列出**启用的**输出，抓取整个 Hyprland 输出画面并经 WebRTC 发给浏览器；输入通过 Hyprland 注入。
- 画面上显示的就是 Chromium 窗口（`--start-maximized`，而 Hyprland 关闭了 gaps/border/圆角/阴影/模糊/动画，并禁用硬件光标，光标由软件渲染进画面，便于远程看到）。
- TailRemote 还会尝试调用 `notify-send` 发通知，因此镜像里带了 `libnotify`（容器里没有通知守护进程，失败不影响功能）。

### 4.3 包信息

- 发布页：`https://github.com/LewisOrton/tailremote/releases/download/v2.2.0/tailremote-2.2.0-1-x86_64.pkg.tar.zst`
- SHA256：`fc80e7be0523727a157eab1d1b6b9eaa6a6a72b0306ef486bf6150908deca766`
- 包内依赖：`wayland libpipewire wl-clipboard curl openssl`；可选依赖：`hyprland libnotify tailscale`（LAN 模式不需要 `tailscale`，镜像不安装）。
- 注意 `curl` 是 tailremote 与 pacman 等包的依赖，因此虽然容器脚本不再需要 curl，镜像里仍然存在 `curl` 包；`unzip` 仅用于构建时解压扩展 zip，安装后即用 `pacman -R --noconfirm unzip` 移除。
- Dockerfile 下载后先做 SHA256 校验再 `pacman -U` 安装。

---

## 5. 容器启动链路设计

### 5.1 进程与权限模型

1. 容器以 root 启动 `entrypoint.sh`（PID 1 之前）。
2. 校验环境变量：
   - `TAILREMOTE_PORT` 为 1–65535 的 TCP 端口；
   - `BROWSE_RELAY_PORT`（默认 19988）只能是 `19988` 或 `19990-19997`（扩展接受列表，见第 6.2 节）；
   - 宽（320–15360）、高（200–8640）、刷新率（1–240）、缩放（0.25–4）；
   - 可选 `BROWSE_PAIRING_CODE`：去掉空格/`-` 并转大写后必须是 8 位 Crockford base32（`0-9A-HJKMNP-TV-Z`，不含 I/L/O/U）；空则归一化为空；
   - 当 `BROWSE_PAIRING_CODE` 非空时拒绝 `TAILREMOTE_PORT == BROWSE_RELAY_PORT`（`network_mode: host` 下 loopback relay 与 TailRemote 共享端口空间）。
   - 不再有 `MCP_PORT`、`MCP_TOKEN`、`OPENCODE_BROWSER_*` 校验。
3. 校验 `/dev/dri`：必须存在至少一个字符设备 `card[0-9]+` **和** 一个 `renderD[0-9]+`；否则打印明确的英文错误说明（列出检测到的 card/render 节点与 GPU 要求、Docker Desktop 不可用）并以非零退出。若设置了 `AQ_DRM_DEVICES` 而路径不存在会警告。
4. 创建 `/run/user/1000`（0700）与 `/home/chromium` 下的缓存/配置目录并 chown 为 1000:1000。
5. 收集 uid 1000 的附加组：主组 1000 + 所有 GPU 字符设备（`/dev/dri/card*`、`renderD*`、`/dev/nvidia*`、`/dev/nvidia-caps/*`）的属组 + root 的附加组（不含 gid 0）。这样无需关心宿主机 `video`/`render` 组的具体 GID，也能兼容 compose 的 `group_add`。
6. 以 root 启动 `/usr/bin/seatd -g chromium -l info`（socket 默认 `/run/seatd.sock`，属组 `chromium`），等待 socket 就绪。`LIBSEAT_BACKEND=seatd`、`SEATD_SOCK=/run/seatd.sock` 传给会话。
7. `setpriv --reuid=1000 --regid=1000 --groups=<gids> --inh-caps=-all --no-new-privs -- env ... session.sh` 降权并 `exec`。`session.sh` 持有 `SEATD_PID`，退出时一并终止 seatd。

说明：没有使用 systemd/user session，因为容器里不需要；Hyprland 以普通前台子进程方式启动即可。Hyprland 0.57 的 `start-hyprland` watchdog 已被查看（`start/src/core/Instance.cpp`），它主要负责崩溃后用安全配置重启等；本项目由容器重启策略 + `session.sh` 日志诊断负责恢复，直接启动 `Hyprland --config ...` 更可控。Hyprland 会打印一条 “launched without start-hyprland” 的警告，属预期。

### 5.2 `session.sh` 流程

1. 设置 Wayland/Hyprland 环境：`XDG_RUNTIME_DIR=/run/user/1000`、`XDG_SESSION_TYPE=wayland`、`XDG_CURRENT_DESKTOP=Hyprland`、`XDG_SESSION_DESKTOP=Hyprland`、`HYPRLAND_NO_SD_NOTIFY=1`、`HYPRLAND_NO_SD_VARS=1`、`HYPRLAND_NO_CRASHREPORTER=1`、`AQ_NO_KMS_REQUIREMENT=1`；有 `/dev/nvidiactl` 时设置 NVIDIA 常见默认环境变量。
2. 清理上一次运行残留的 `$XDG_RUNTIME_DIR/hypr` 与 Wayland socket。
3. 启动 `Hyprland --config /etc/tailremote-container/hyprland.lua`，轮询 `$XDG_RUNTIME_DIR/hypr/*/.socket.sock` 发现实例签名并导出 `HYPRLAND_INSTANCE_SIGNATURE`；随后在 `$XDG_RUNTIME_DIR` 中发现 `wayland-*` socket 并导出 `WAYLAND_DISPLAY`。Hyprland 提前退出或 30 秒超时则输出 Hyprland 日志尾部与排查建议。
4. 创建/配置 `TAILREMOTE`（见第 3 节），禁用其他输出，聚焦 `TAILREMOTE`。
5. 启动后台 `monitor_guard`。
6. 准备扩展副本（不启动任何 relay/CLI/MCP 进程，细节见第 6.2/6.3 节）：
   - 检查 `/opt/opencode-browse/extension/manifest.json` 存在；
   - 将只读扩展目录复制到 `$HOME/.config/tailremote-container/extension`（先清空旧副本）；
   - 若设置了 `BROWSE_PAIRING_CODE`（entrypoint 已归一化/校验，session 里再校验一次），把 `{"code":"<8位>","port":<BROWSE_RELAY_PORT>}` 以 umask 077 写入 `relay-pairing.json` 并记录日志；未设置则明确记录“无配对提示，请从扩展 UI 配对或设置 BROWSE_PAIRING_CODE”。
7. 启动 Chromium 守护子 shell：
   - Chromium 参数：`--no-sandbox --disable-dev-shm-usage --ozone-platform=wayland --password-store=basic --no-first-run --no-default-browser-check --hide-crash-restore-bubble --user-data-dir=/home/chromium/.config/chromium --load-extension=$HOME/.config/tailremote-container/extension --disable-features=DisableLoadExtensionCommandLineSwitch --window-size=W,H --start-maximized`；
   - 输出重定向到 `/home/chromium/.cache/tailremote-container/chromium.log`，退出后 2 秒自动重启，PID 写入 `chromium.pid` 供清理使用。
8. 读取/生成 TailRemote token（环境变量 `TAILREMOTE_TOKEN` 优先，否则读取或生成 `$HOME/.config/tailremote-container/token`），启动 `tailremote up --direct --token "$token" --port "$TAILREMOTE_PORT" --headless`（子进程，stdout 直接进容器日志，方便看到 Viewer URL/Auth Token）。
9. 用 `wait -n` 等待 TailRemote 或 Hyprland 任一退出；随后触发 `cleanup()`：依次 TERM → 等待最多 3 秒 → KILL 清理 Chromium、守护循环、Hyprland、TailRemote、seatd，最后以相应退出码退出。compose 的 `restart: unless-stopped` 负责重新拉起。

### 5.3 Lua 配置（`/etc/tailremote-container/hyprland.lua`）

- 从环境变量读取宽/高/刷新率/缩放（entrypoint 已校验，Lua 侧再 `tonumber(...) or 默认值` 兜底）。
- `hl.monitor({ output = "", disabled = true })` + `hl.monitor({ output = "TAILREMOTE", mode = "WxH@FPS", position = "0x0", scale = S })`。
- `general.gaps_in/gaps_out/border_size = 0`；`decoration.rounding = 0`、阴影/模糊关闭；`animations.enabled = false`；`misc.disable_hyprland_logo = true`、`force_default_wallpaper = 0`、`disable_splash_rendering = true`；`cursor.no_hardware_cursors = 1`（值为 1 表示软件光标，见 `Monitor.cpp::shouldUseSoftwareCursors()`）。
- `hl.env("XCURSOR_THEME", "Adwaita")`、`XCURSOR_SIZE/HYPRCURSOR_SIZE = 24`；因此镜像安装了 `adwaita-cursors`。
- 已用镜像内 `Hyprland --verify-config --config /etc/tailremote-container/hyprland.lua` 验证（输出 `config ok`）。

---

## 6. LAN（direct）模式与 Browse 集成

### 6.1 拓扑与网络

- 单一 `docker-compose.yml`：`network_mode: host`，`TAILREMOTE_PORT`（默认 7442）直接监听在宿主机所有接口上，无需端口映射。
- 使用 host network 的原因：TailRemote 的 HTTP 信令之外还有 WebRTC 媒体流（ICE/DTLS/SRTP，走动态 UDP 端口），host network 能让这些流量直接通过宿主机接口收发，并让候选地址就是宿主机 LAN IP，避免容器 NAT 导致的连接问题。代价是占用宿主机端口，且防火墙需要允许相应流量。
- compose 传给容器的环境变量精简为 `TAILREMOTE_PORT`、`TAILREMOTE_TOKEN`、宽/高/刷新率/缩放、`BROWSE_PAIRING_CODE`、`BROWSE_RELAY_PORT`、`AQ_DRM_DEVICES`、NVIDIA 两个变量以及构建期的 `EXTRA_PACKAGES`/`PACMAN_DISABLE_SANDBOX`；没有 MCP/Tailscale/Browse CLI 相关变量。
- token 处理：`TAILREMOTE_TOKEN` 非空时直接使用；否则读写 `$HOME/.config/tailremote-container/token`，不存在时用 `openssl rand -hex 16` 生成 32 位十六进制 token 并以 600 权限保存。脚本显式传入 `--token`，保证重启后 Viewer URL 不变。
- 传输安全：TailRemote `--direct` 与 Browse relay WebSocket 都是明文，本项目不内置 TLS。README 明确要求只在可信 LAN/VPN 使用、用防火墙限制来源、跨不可信网络时前置 TLS/VPN 隧道。
- 监听地址：TailRemote 2.2.0 的 direct 模式硬编码 `0.0.0.0`，没有 bind 地址参数；如需限制来源，使用宿主机防火墙或前置反向代理。

### 6.2 扩展与 relay 协议（v0.5.1，协议版本 3）

通过阅读镜像内扩展源码（`/opt/opencode-browse/extension/background.js`、`assets/protocol-*.js`、`assets/relay-form-*.js`、`assets/onboarding-*.js`、`assets/settings-*.js`、`manifest.json`）并在真实 headless Chromium + 真实 relay 上实验，确认了以下机制：

- **连接地址与端口**：后台 service worker 打开 `ws://${host}:${port}/extension`。未配置时默认 `host=127.0.0.1`、`port=19988`；支持的 relay 端口列表为 `19988` 和 `19990-19997`（`assets/protocol-*.js` 中 `c` 校验函数）。扩展会通过 `GET /version`（带 header `x-browse-install: probe`）探测/校验 relay。
- **存储配置（`chrome.storage.local`）**：键包括 `agentRelayAddress`（字符串，形如 `host` 或 `host:port`，解析函数会去掉 `ws://`/`wss://` 前缀和 `/extension` 路径，拒绝带用户名密码/路径/查询的地址，把 `localhost`/`[::1]` 归一化为 `127.0.0.1`）、`agentRelayPort`、`agentRelayPairingCode`、`agentRelayCodePort`、`agentRelayTokens`（按 `host:port` 保存长期 token）、`agentRelaySpentCodes` 等。解析逻辑：若地址带端口、或 host 不是 `127.0.0.1`、或显式设置了 `agentRelayPort`，则 `automatic:false`，直接使用配置的 host/port（默认端口 19988）；否则为 `automatic:true`（默认 `127.0.0.1`，端口可来自发现/提示）。
- **配对提示 `relay-pairing.json`**：扩展启动时会 `fetch(chrome.runtime.getURL("relay-pairing.json"))`，但只解析 `code`（Crockford 8 位）和 `port`（必须是上述支持端口之一），且**仅当 `automatic === true`（即默认 `127.0.0.1` 且未手动覆盖端口）时才会使用**。它不支持写远程 host，因此远程 relay 首次配对必须在扩展 UI 中填写地址和配对码，或通过其他方式预置 `chrome.storage.local`。
- **握手认证**：连接后先发 `protocol`（`protocolVersion: 3` + 浏览器能力/profile 信息）；随后 `auth.challenge` → `auth.code`（一次性配对码）→ `auth.token`（扩展用 ECDH 公钥包裹长期 token）→ `auth.response`（token proof）。配对码来自控制端 `browse pair`，10 分钟有效、只能用一次；长期 token 存入 `chrome.storage.local` 的 `agentRelayTokens`，后续重连直接使用 token。
- **relay 侧状态**：状态目录含 `relay-token`、`pairing-codes.json`、`browser-tokens.json`、extension pairings 等；WebSocket 关闭码：4001 被更新的连接替换、4002 hello/存活探测失败、4003 协议不兼容、4004 已有另一个浏览器/profile 连接、4005 relay 需要配对（扩展过旧）、4006 配对失败、4007 用户断开。
- **认证后的控制协议**：relay 通过 WebSocket 下发 JSON 命令（`id`/`method`/`params`），允许方法含 `ping`、`debugger.attach/detach/sendCommand`、`tabs.create/remove/focus/group/pages/windows/cleanup`、`pageStatus.set/clear`、`settings.get/set` 等；扩展通过 `chrome.debugger`（CDP）、`chrome.tabs`、`chrome.tabGroups`、`chrome.scripting`、`content.js` 操作浏览器，权限声明包括 `debugger`、`tabs`、`tabGroups`、`storage`、`alarms`、`webNavigation`、`webRequest`、`scripting`、`notifications` 和 `<all_urls>` host 权限。
- **relay 监听行为实测**：`browse set hostname 0.0.0.0` 会把 hostname 写入控制端配置文件（`~/.config/browse/config.json`）；随后 `browse serve` 实际监听 `0.0.0.0:19988`（在测试容器中检查 `/proc/net/tcp` 为 `00000000:4E14`，且另一容器可通过容器网络访问），但日志仍打印 `browse relay listening at http://127.0.0.1:19988`。排查时不要依赖日志里的地址。
- **控制端 CLI/MCP 形态**：`browse mcp` 只有 stdio 模式（`--help` 仅提供 `--tools` 等参数，没有远程 relay 参数）；`browse install --remote` 的语义是“远程浏览器连接本机 relay”，正好对应本拓扑：它在控制端打开 relay、打印地址和配对码并配置 agent。`browse pair --wait-seconds 0` 会生成一次性码后立即以 1 退出（无人等待确认），适合脚本预生成码；正常配对用 `browse pair` 等待浏览器兑换。

### 6.3 为什么把配对提示做成可选的环境变量

需求确认的拓扑是控制端在“另一台电脑”，扩展的 `relay-pairing.json` 无法指定远程 host，所以远程首次配对由扩展 UI 完成。只有在控制端恰好就是 Docker 宿主机时，由于 compose 使用 `network_mode: host`，容器内 `127.0.0.1` 与宿主机 loopback 相同，默认 relay 地址 `127.0.0.1:19988` 可直接连通。为方便这一类部署，增加可选机制：

- `BROWSE_PAIRING_CODE`：由用户在宿主机执行 `browse pair` 得到的一次性码（可带 `-`/空格/小写，entrypoint 归一化为 8 位 Crockford 码并校验），`BROWSE_RELAY_PORT` 默认 19988，只允许 `19988` / `19990-19997`。
- `session.sh` 只在变量非空时写 `relay-pairing.json`（600）；此时 Chromium 启动后扩展自动读取并完成一次配对。该机制不引入任何额外进程/二进制，也不影响远程 relay 用法（远程部署保持变量为空即可）。
- 未设置时不会写入 `relay-pairing.json`，日志明确提示从扩展 UI 配对。

### 6.4 版本固定、扩展 ID 与 manifest key 注入

- 扩展固定为 v0.5.1 的 GitHub release zip：`https://github.com/anomalyco/browse/releases/download/v0.5.1/browse-extension-0.5.1.zip`，SHA256 `49a592cd3c2c6131c332da08a496aa22f1eb4f50c978e0d29960d84f96560e42`。
- 稳定版扩展 zip 是商店构建，manifest 里**没有 `key` 字段**。Chromium 通过 `--load-extension` 加载未打包扩展时，如果 manifest 没有 `key`，扩展 ID 由目录路径派生；而 Browse relay 的扩展协议只信任固定来源 `chrome-extension://afeafocngkodbmaipcngoamamfmekgfo`，不匹配时扩展无法配对/连接。
- 解决办法：把 Browse 源码 `public/manifest.json` 中的公钥（392 字符 Base64）存到 `opencode-browse/extension-manifest-key`。Dockerfile 解压扩展后依次断言：文件非空；由公钥按 Chrome 扩展 ID 规则（`base64 -d | sha256sum`，取前 32 位十六进制并映射 `0-9a-f` → `a-p`）算出的 ID 等于 `afeafocngkodbmaipcngoamamfmekgfo`；manifest 的 `version` 等于 `BROWSE_VERSION` 且原本 `.key == null`；然后用 `jq` 注入 `key`。注入后的扩展目录 `/opt/opencode-browse/extension` 归 root 所有、只读（`a+rX,go-w`）。
- `session.sh` 每次启动把扩展复制到可写的 `/home/chromium/.config/tailremote-container/extension`，因为扩展可能需要读取同目录下的 `relay-pairing.json`。
- Chromium 启动参数包含 `--load-extension=$HOME/.config/tailremote-container/extension` 与 `--disable-features=DisableLoadExtensionCommandLineSwitch`（Chromium 159 仍允许命令行加载未打包扩展所需）。
- 控制端需要安装与扩展协议兼容的 Browse CLI：本仓库对应/验证版本为 v0.5.1（npm 包 `@opencode/browse@0.5.1`，其平台二进制包 `@opencode/browse-linux-x64@0.5.1`；协议版本 3）。控制端现在不再使用镜像内的 CLI（镜像内已无 `browse`）。

### 6.5 与旧拓扑的对比及为什么不再需要 `mcp-bridge`

- 旧拓扑：relay 与 Browse CLI 在容器内（relay 只在 loopback），为了把浏览器控制能力交给 LAN 上的 agent，需要额外用 Go 写一个 `mcp-bridge`，把单个 `browse mcp` stdio 子进程包装成带 Bearer 鉴权的 LAN MCP Streamable HTTP 端点（并处理 JSON-RPC ID 重映射、并发、SSE、取消等），同时引入 `MCP_PORT`/`MCP_TOKEN`。该实现（以及 6 个 Go 单元测试与 27 项真实 headless 集成断言）在切换拓扑前已完整通过。
- 新拓扑：agent 与 relay 位于同一台控制端电脑。OpenCode 通过 local MCP（stdio）直接运行 `browse mcp`，它访问本机 relay；不需要 HTTP 端点、Bearer token 鉴权层、Go 桥接或 `mcp-bridge/` 目录。Docker 容器只负责浏览器端（Chromium + 扩展 + TailRemote），因此镜像移除了 Go 构建阶段、Browse CLI npm tarball、`browse serve`/`browse pair`/`mcp-bridge` 启动逻辑和旧环境变量。
- 控制端 OpenCode v2 的 local MCP 配置路径是 `mcp.servers.<name>`（v1 的 `mcp.<name>` 不适用），可用 `opencode mcp add browse -- browse mcp` 生成：
  ```jsonc
  {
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
- 旧拓扑中实测过 OpenCode v2.2.2 的冷启动 MCP 配置识别问题（上游 issue #54192 / #62902）：冷启动 `opencode mcp list --standalone` 可能返回 `No MCP servers configured`；绕过方式是启动常驻 `opencode serve` 后用 `opencode --server ... mcp list` 查询（旧 remote MCP 场景验证）。新 local MCP 场景尚未单独做 OpenCode 端到端复测，README 中已如实标注。

### 6.6 安全边界

- TailRemote（7442）明文 HTTP + token；token 在首次自动生成时会打印到容器日志中。
- Browse relay（19988）在控制端使用明文 `ws://`，配对码只保护首次配对，之后使用长期 token；能访问 relay WebSocket 或拿到 token 的人可以控制已连接的浏览器（标签页、导航、页面脚本、profile 中的登录态/Cookie）。relay 同一时间只允许一个浏览器/profile 连接（4004 冲突）。
- 扩展权限很高（`debugger`、`<all_urls>` 等），这是 Browse 能够驱动真实浏览器的前提；Chromium 在容器内以 `--no-sandbox` 运行。
- 因此本项目只面向可信 LAN/VPN：控制端 19988 只对 Docker 宿主机/可信网段开放（或走 VPN），TailRemote 端口限制来源，跨不可信网络自行加 TLS/VPN 隧道；不要当成多租户隔离方案。

---

## 7. GitHub Actions 与 GHCR

- 工作流 `.github/workflows/publish.yml`：
  - 触发：push `main`、push `v*` 标签、PR、每周一 cron、`workflow_dispatch`。
  - `permissions: contents: read, packages: write`；`docker/login-action@v3` 用 `GITHUB_TOKEN` 登录 `ghcr.io`。
  - 镜像名在步骤中用 `${GITHUB_REPOSITORY,,}` 转小写（GHCR 要求小写）。
  - `docker/metadata-action@v5` 生成标签：默认分支 `latest`、分支名、PR `pr-N`、`sha-<full>`、semver（`vX.Y.Z` → `X.Y.Z`、`X.Y`）；OCI 描述标签更新为 Chromium + TailRemote + 预装 OpenCode Browse 扩展（连接到另一台电脑上的 relay）。
  - `docker/build-push-action@v6`，`platforms: linux/amd64`，`push` 仅在非 PR 时为 true，`cache-from/to: type=gha`。
  - 定时重建用于自动带上 Arch 仓库里 Chromium/Hyprland/Mesa 的更新（镜像内容因此不可复现地随时间变化；需要可复现构建时需自行固定 Arch 快照，未包含在本次范围内）。
- 镜像体积优化：
  - 移除了 Go 多阶段构建、Browse CLI npm tarball、`mcp-bridge`；最终镜像没有 `browse`、`mcp-bridge`、`go`、`tailscale`。
  - 未安装 `libva-mesa-driver`（AMD 的 VA-API 由 `mesa` 提供）、未安装 `tini`/`dumb-init`（compose 使用 `init: true`）、未安装中文字体（通过 `EXTRA_PACKAGES=noto-fonts-cjk` 可选安装）。
  - `unzip` 只在构建阶段解压扩展 zip，随后 `pacman -R --noconfirm unzip` 移除；`curl` 保留是因为 tailremote/pacman 等包的依赖无法移除。
  - 扩展 zip 与 TailRemote 包只在构建层临时下载，校验/安装后删除；`pacman -Scc` 并清理 `/var/cache/pacman/pkg`、`/var/lib/pacman/sync`、`/tmp`。
  - 当前本地测试镜像 `chromium-remote:new` 为 **587 MB**（`/usr/lib/chromium` 约 423 MB、扩展约 600 KB；旧拓扑镜像 595 MB，多出的 Browse CLI 约 12 MB + `mcp-bridge` 约 6.4 MB 已移除；包版本随 Arch 滚动略有差异）。

---

## 8. 本地验证记录

环境：macOS 上的 Docker，服务端架构 `arm64`，无 `/dev/dri`；通过 binfmt 以 `linux/amd64` 运行 `archlinux:base`，构建参数 `PACMAN_DISABLE_SANDBOX=1`（本机模拟环境 x86_64 pacman 沙箱报错，正常 Linux 主机/CI 用默认 0 即可）。

已执行：

1. **构建**：`docker build --platform linux/amd64 --build-arg PACMAN_DISABLE_SANDBOX=1 -t chromium-remote:new .` 成功；TailRemote 包、Browse 扩展 zip 的 SHA256 校验通过；Dockerfile 的扩展断言（公钥算出 ID 为 `afeafocngkodbmaipcngoamamfmekgfo`、manifest `version == 0.5.1`、注入前 `.key == null`）全部通过；镜像 `chromium-remote:new` 为 587 MB（ID `7105972000e3`）。
2. **镜像内容**：`browse`、`mcp-bridge`、`go`、`tailscale`、`unzip` 命令均不存在；`/opt/opencode-browse/extension/manifest.json` 版本 0.5.1、`key` 长 392 字符、公钥计算的 ID 为 `afeafocngkodbmaipcngoamamfmekgfo`；`/opt/opencode-browse` 为 root 所有只读。版本：TailRemote 2.2.0、Chromium 159.0.8154.107、Hyprland 0.57.2、jq 1.8.2、OpenSSL 4.1.1、curl 8.24.0。
3. **Hyprland 配置**：以 uid 1000 运行 `Hyprland --verify-config --config /etc/tailremote-container/hyprland.lua` 输出 `config ok`。
4. **entrypoint 校验 19 项全部通过**：旧 `MCP_PORT`/`MCP_TOKEN` 被忽略并继续到 GPU 检查；`BROWSE_RELAY_PORT` 非法/不支持端口（19989、70000）被拒，19990/19997 通过；`BROWSE_PAIRING_CODE` 非法长度/非法字母 I/含空格被拒，`abcd-efgh` 和 `abcd1234` 归一化通过；仅设置配对码时 `TAILREMOTE_PORT == BROWSE_RELAY_PORT` 冲突被拒、不设配对码时同端口允许；非法 `TAILREMOTE_PORT`/宽/scale；非 root 启动被拒；合法配置到达 `no usable DRM GPU found` 并以 1 退出。
5. **mock 行为测试共 66 项断言全部通过**（在 `chromium-remote:new` 上临时加装 Python 与 mock 构建的测试镜像；mock 了 Hyprland socket/`hyprctl` 状态机/`tailremote`/`chromium`）：
   - 三种配置各 21 项：无配对码、`BROWSE_PAIRING_CODE=abcd-efgh` + `BROWSE_RELAY_PORT=19990`、自定义 `TAILREMOTE_TOKEN=myfixedtoken`。覆盖 `--direct --token ... --port 7442 --headless` 参数与 token 权限 600/持久化/环境变量优先、`TAILREMOTE` 模式/缩放（自定义 1600x900@60、scale 1.25）、物理输出禁用与聚焦、守护循环重建 `TAILREMOTE` 与禁用 `FALLBACK`、Chromium 参数（`--ozone-platform=wayland`、`--window-size`、`--start-maximized`、`--load-extension=...`、`--disable-features=DisableLoadExtensionCommandLineSwitch`）与退出重启、扩展副本 manifest/key 与属主 uid 1000、无配对码时不写 `relay-pairing.json`、有码时写入权限 600 的 `{"code":"ABCDEFGH","port":19990}`、无 `mcp-token`、容器内无 19988/19989 监听、无 `browse`/`mcp-bridge` 子进程、未调用 tailscale、SIGTERM 退出码 0 且 mock 子进程全部清理。
   - 另 3 项：强制结束 mock TailRemote 后会话以非零码退出并清理 Hyprland/Chromium。
6. **真实远程 relay 跨容器集成测试**（非 loopback）：测试网络 `browse-test-net` 上：
   - `relay` 容器（仅测试时使用旧镜像，提供 Browse CLI 0.5.1）：`browse set hostname 0.0.0.0`、`browse serve`、`browse pair --wait-seconds 120`，确认 `/proc/net/tcp` 监听 `00000000:4E14`（0.0.0.0:19988）；`/version` 返回 `extensionProtocol: {min:3, version:3}`、配对 `opencode-browser-pairing-v3`。
   - `browser` 容器使用新镜像，headless Chromium 159（`--headless=new --no-sandbox --disable-gpu`）加载 `/opt/opencode-browse/extension` 副本；网络模式未使用 host，而是 Docker 用户网络，relay 地址为容器名 `relay:19988`。
   - 通过 Chromium DevTools Protocol 连接扩展 service worker，写入与扩展 UI 等价的存储配置：`agentRelayAddress: "relay:19988"`、`agentRelayPairingCode: "<一次性码>"`（并清空 `agentRelayPort`/tokens）；扩展随即配对成功：`browse pair` 输出 `✓ Paired Chromium on 172.18.0.3.`，`/extension/status` 返回 `connected:true, origin:"chrome-extension://afeafocngkodbmaipcngoamamfmekgfo", protocolVersion:3, version:"0.5.1", browserConnected:true`，`browse pair --list` 列出已配对浏览器。
   - 控制端经 relay 实际控制：`browse navigate https://example.com` 返回 `navigated:true, status:200, title:"Example Domain", tab:20952044, browser:"chromium-172-18-0-3"`；`browse tabs` 列出该标签页。
   - 控制端 `browse mcp` stdio 会话：发送 `initialize`、`notifications/initialized`、`tools/call status`，返回 `{"connected":true,"pairingState":"connected","extension":{"origin":"chrome-extension://afeafocngkodbmaipcngoamamfmekgfo","protocolVersion":3,"version":"0.5.1",...}}`。
   - 重启 `browser` 容器（同一 Chromium profile、同一份扩展存储，不再写入存储/不重新配对）后，轮询约 2 秒即重新连接：`connected:true, protocolVersion:3, origin` 相同；`browse tabs` 可用。验证了长期 token 持久化重连。
7. **loopback 自动配对提示实测**：在新镜像容器内临时只读挂载 Browse CLI 0.5.1 二进制（仅测试，不在镜像内），按 `session.sh` 的格式写入权限 600 的 `relay-pairing.json`（如 `{"code":"PZK34KTQ","port":19988}`），启动 headless Chromium 159 加载扩展副本；轮询 relay `/extension/status` 约 3 秒后 `connected:true, origin:"chrome-extension://afeafocngkodbmaipcngoamamfmekgfo", protocolVersion:3, version:"0.5.1"`。验证了扩展自动读取同目录提示文件并配对。
8. **OpenCode local MCP 配置生成**：在临时 HOME/目录运行 `opencode mcp add browse -- browse mcp`（OpenCode v2.2.2，宿主机），生成 `opencode.json`：`mcp.servers.browse = {type:"local", command:["browse","mcp"]}`。未用 OpenCode agent 对新拓扑做完整端到端驱动。
9. **静态检查**：`bash -n entrypoint.sh session.sh` 通过；`docker compose config` 解析成功且只包含 TailRemote/Browse 相关变量；`docker-compose.yml` 与 `.github/workflows/publish.yml` 用 PyYAML 解析通过（本机无 actionlint）。

未执行（受环境限制）：真实 GPU/DRM 上 Hyprland 启动、TAILREMOTE 输出创建与物理输出禁用、TailRemote 硬件编码与 WebRTC 推流、输入注入、NVIDIA、宿主机防火墙对 host network UDP 的影响、真实 Wayland/Hyprland 会话中通过扩展 UI 点击完成首次配对（远程协议配对已用 headless Chromium + CDP 模拟 UI 保存的存储配置验证；loopback 提示路径已实测）、真实跨机 LAN 防火墙规则、`browse install --remote` 交互流程、OpenCode agent 端到端、compose 命名卷重建后的重连（同容器重启已验证）、GHCR 工作流实际运行。

### 首次在真实 GPU Linux 主机上的验证清单（建议）

1. 在 Docker 宿主机 `docker compose up -d --build`，`docker compose logs -f chromium-remote`：
   - 确认 `DRM devices`、`seatd is listening`、`Starting LAN-mode session`、`Hyprland ready`、`TAILREMOTE is active`、`Preparing OpenCode Browse extension`、`Starting Chromium`、`TailRemote 2.2.0 running`、`Viewer URL`/`Auth Token`。
2. 在控制端电脑安装 Browse CLI v0.5.1，`browse set hostname 0.0.0.0`、`browse serve`、`browse pair`；确认控制端防火墙放行 19988 给 Docker 宿主机，且从宿主机 `curl http://<控制端IP>:19988/version` 成功。
3. 在同一 LAN 的浏览器打开 Viewer URL，确认能看到 Chromium、键鼠可操作；用 TailRemote 在容器 Chromium 的扩展 UI 中填控制端地址和配对码，确认控制端 `browse pair` 显示 `✓ Paired ...`、`browse status --json` 中 `extension.connected: true`、`protocolCompatible: true`、`origin` 为固定扩展 ID；`browse tabs` / `browse navigate https://example.com` 可用。
4. 在控制端用 OpenCode local MCP（`browse mcp`）连接并让 agent 执行一个简单任务；检查 `opencode mcp list` 或日志中 browse 已连接。
5. 在容器内检查 `/home/chromium/.cache/tailremote-container/chromium.log` 无扩展加载错误；确认 `/home/chromium/.config/tailremote-container/extension/manifest.json` 含 `key`。
6. 重启容器（`docker compose restart chromium-remote`）确认扩展无需重新配对即可自动重连（长期 token 保存在 `chromium-home` 卷的 Chromium profile 中）；如失败检查 profile 是否真的持久化在卷内、relay 是否更换了状态/撤销了 token。
7. 测试防火墙：确认控制端 19988 只对 Docker 宿主机/可信网段开放、TailRemote 7442 只对可信网段开放；如黑屏先检查宿主防火墙的 WebRTC UDP 放行与 GPU 编码驱动（可加 `EXTRA_PACKAGES=libva-utils` 后运行 `vainfo`）。
8. 观察宿主机显示是否受影响（若宿主机桌面也在使用同一 GPU），必要时改用无头主机/另一张卡并设置 `AQ_DRM_DEVICES`。

---

## 9. 版本与参考来源

| 组件 | 版本（构建时） | 备注 |
| --- | --- | --- |
| Arch 基础镜像 | `archlinux:base`（滚动） | 构建时 `pacman -Syu` |
| Hyprland | 0.57.2-5 | 下游依赖含 aquamarine 0.16.0-1、xorg-xwayland 等 |
| Chromium | 159.0.8154.107-1 | Arch 包 |
| seatd | 0.9.3-1 | libseat 后端 |
| Mesa / libva | 26.3.2-1 / 2.24.1-1 | AMD VA-API 走 Mesa，Intel 另有 intel-media-driver / libva-intel-driver |
| TailRemote | 2.2.0-1 | 官方 release 包，SHA256 见第 4.3 节；LAN 模式，不安装 Tailscale |
| Browse Chromium 扩展 | 0.5.1 | GitHub release `browse-extension-0.5.1.zip`（SHA256 `49a592cd3c2c6131c332da08a496aa22f1eb4f50c978e0d29960d84f96560e42`）；注入 `opencode-browse/extension-manifest-key` 公钥后装到 `/opt/opencode-browse/extension`；协议版本 3 |
| Browse CLI（控制端，不在镜像内） | 0.5.1 | 控制端自行安装：npm 包 `@opencode/browse@0.5.1`（平台包 `@opencode/browse-linux-x64@0.5.1`）；须与扩展协议兼容 |
| 额外工具（镜像内） | jq、curl（依赖）、openssl、wl-clipboard、libnotify、adwaita-cursors、ttf-liberation、ttf-dejavu | `unzip` 仅构建期存在，构建后移除 |

源码/资料位置（调研期间克隆/查阅）：

- TailRemote：`https://github.com/LewisOrton/tailremote`（tag `v2.2.0`）
- Hyprland：`https://github.com/hyprwm/Hyprland`（tag `v0.57.2`；重点 `src/config/lua/bindings/LuaBindingsConfigRules.cpp`、`src/config/shared/monitor/MonitorRuleManager.cpp`、`example/hyprland.lua`、`start/src/core/Instance.cpp`）
- aquamarine：`https://github.com/hyprwm/aquamarine`（tag `v0.16.0`；重点 `src/backend/Session.cpp`、`src/backend/drm/DRM.cpp`、`src/backend/Headless.cpp`、`src/backend/Backend.cpp`）
- seatd：`https://git.sr.ht/~kennylevinsen/seatd`（0.9.3；`seatd/seat.c`、`seatd/seatd.c`）
- 先例项目：`https://github.com/remominor/omarchy-docker`（全量 `/dev/dri` 映射、`AQ_NO_KMS_REQUIREMENT=1`、Lua 显示器规则与 `monitor-guard` 模式）
- OpenCode Browse 产品页：`https://opencode.ai/product/browse`
- OpenCode Browse 源码与发布：`https://github.com/anomalyco/browse`（tag `v0.5.1`；`public/manifest.json` 是扩展公钥来源，release 资产为 `browse-extension-0.5.1.zip`；扩展源码 `background.js` / `assets/protocol-*.js` 等用于核对连接、存储键与配对提示逻辑）
- OpenCode Browse CLI npm：`https://www.npmjs.com/package/@opencode/browse`（`@opencode/browse@0.5.1`；旧拓扑曾使用 `@opencode/browse-linux-x64@0.5.1` tarball，SHA256 `d76643b59d07174939417155d450b0f3c74e140c6fdd7dc8f1172e33eb8bfda8`）
- OpenCode 本地/远程 MCP 文档与冷启动问题：`https://opencode.ai/docs/mcp-servers`、`https://github.com/anomalyco/opencode/issues/54192`（#62902 为重复 issue）

---

## 10. 后续可考虑项（未实现）

- 可选健康检查：容器内无法再检查 relay（relay 在控制端）；可检查 Chromium/TailRemote 进程或通过控制端 `browse status` 做外部探活，目前未加 HEALTHCHECK。
- 可选 TLS/VPN：TailRemote（7442）与控制端 Browse relay（19988）均为明文；跨不可信网络需自行前置 TLS 反向代理/VPN 隧道。Browse relay 本身不提供 TLS，这是上游限制。
- 首次远程配对目前依赖扩展 UI 手动操作；如果 Browse 后续版本支持在 `relay-pairing.json` 中指定远程 host 或有受支持的预置配置方式，可在保持“镜像只含扩展”的前提下增加自动化配对。暂无官方支持的远程预置方案，不建议伪造 `chrome.storage.local` 文件。
- 在 GitHub Actions 工作流里加入镜像冒烟测试（检查无 `browse`/`mcp-bridge`/`go`/`tailscale`、扩展 manifest 版本/key/ID、entrypoint 参数校验、Hyprland `--verify-config`）。
- 跟踪 OpenCode 冷启动 MCP 问题（#54192）的修复进展；必要时更新 README 中的兼容性说明。
- 跟踪 OpenCode Browse 新版本：升级 `BROWSE_VERSION`/`BROWSE_EXTENSION_SHA256` 时，同步升级控制端 CLI，重新确认协议版本、扩展 zip manifest 的 `key` 状态、公钥与 relay 信任的扩展 ID 是否变化、`relay-pairing.json` 的 host/port 限制是否变化，并重跑 headless 远程配对/控制测试。
- TailRemote 2.2.0 的 direct 模式硬编码监听 `0.0.0.0`；如需限制来源 IP，目前只能依赖宿主机防火墙。
- 固定 Arch 包快照以实现可复现构建；自动跟踪 TailRemote 新版本（目前手动更新 Dockerfile ARG）。
- 端到端自动化测试（需要带 GPU 的自托管 runner），包括真实 Wayland/Hyprland 下扩展 UI 配对、跨机 LAN 防火墙下容器出站连接控制端 relay、OpenCode 端到端驱动。
