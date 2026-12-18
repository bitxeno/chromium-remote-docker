# chromium-remote：Ubuntu / Selkies 版本

这是给**无头 Docker 宿主机**（例如 OpenWrt / ImmortalWrt x86 小主机）用的变体。原来的 Arch + Hyprland + TailRemote 版本需要真实 DRM card 节点、seatd 的 VT 和硬件 VA-API/NVENC 编码，headless 环境里无法满足；本版本保留 Chromium 和 OpenCode Browse 扩展，但把远程桌面交给 Selkies（Xvfb/X11 + WebRTC）。

涉及文件：

- `Dockerfile.ubuntu` — 基于 `ghcr.io/selkies-project/selkies/base:main-ubuntu26.04`
- `docker-compose.ubuntu.yml` — 发布一个端口，不需要 `network_mode: host`，不需要 `/dev/dri`
- `rootfs.ubuntu/` — 扩展准备、入口校验和 Chrome 自启动

## 使用

在 `.env` 里至少设置：

```dotenv
SELKIES_BASIC_AUTH_PASSWORD=换一个强密码
```

然后：

```sh
docker compose -f docker-compose.ubuntu.yml pull
docker compose -f docker-compose.ubuntu.yml up -d --build
```

浏览器打开 `http://<宿主机 IP>:3000/`，用 `SELKIES_BASIC_AUTH_USER`（默认 `chromium`）和上面设置的密码登录。

Agent 一侧仍然和原版一样：在控制电脑上运行 `browse serve`，然后在容器里点开扩展 → 设置 → “Connect an agent on another computer”，填控制电脑的 `IP:19988` 和一个新的 `browse pair` 一次性码。本版本默认使用 bridge 网络，所以 `BROWSE_PAIRING_CODE` 写入的 `127.0.0.1` 提示只适用于 relay 也在容器内的情况；relay 在宿主机时请走扩展设置里的地址，或自行把 compose 改成 `network_mode: host`。

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `SELKIES_PORT` | `3000` | WebRTC 远程桌面的 HTTP 端口 |
| `SELKIES_BASIC_AUTH_PASSWORD` | 空（必填） | 登录密码；也可用 `PASSWORD` |
| `SELKIES_BASIC_AUTH_USER` | `chromium` | 登录用户名 |
| `SELKIES_ENABLE_BASIC_AUTH` | `true` | 设为 `false` 可免密，仅限可信网络 |
| `TAILREMOTE_WIDTH` / `TAILREMOTE_HEIGHT` | `1920` / `1080` | 同时设置 Selkies 输出尺寸和 Chrome 窗口大小 |
| `BROWSE_RELAY_PORT` | `19988` | 控制电脑上 Browse relay 的端口 |
| `BROWSE_PAIRING_CODE` | 空 | 可选的一次性配对码，10 分钟内有效 |
| `CHROMIUM_REMOTE_IMAGE` | `chromium-remote-ubuntu:local` | 镜像名；可改成 GHCR 预构建镜像 |
| `CHROME_DEB_URL` | Google Chrome 稳定版 .deb | 构建参数，可改成固定版本 URL |

Chrome 使用 `--no-sandbox` 启动，与 Arch 版本一致；不需要给容器额外 capability 或 privileged。`/dev/dri` 可选：有 GPU 时 Selkies 会用 render node 加速，没有则退回软件渲染。

## 与 Arch 版本的差异

| | Arch 版本 | 本版本 |
| --- | --- | --- |
| 桌面 | Hyprland（Wayland）+ seatd | Selkies 自带 Xvfb / X11 |
| 远程控制 | TailRemote（只支持硬件编码） | Selkies WebRTC（软件可用） |
| GPU | 必须有 `card*` + `renderD*` | 可选，软件回退 |
| VT / DRM master | 必需 | 不需要 |
| 镜像层 file capability | 有（`newgidmap`），在不带 `CONFIG_EXT4_FS_SECURITY` 的 OpenWrt 内核上拉取失败 | 无，可在该内核上直接拉取 |
| 网络 | `network_mode: host` + 7442/relay 端口 | 发布 3000，relay 仍是出站连接 |
| 浏览器 | Chromium | Google Chrome（Ubuntu 的 chromium-browser 是 snap 过渡包，容器内不可用） |

扩展 ID 由注入的 manifest `key` 决定，两版一致（`afeafocngkodbmaipcngoamamfmekgfo`），所以 Browse relay 无需改动。

## 构建说明

不要基于 `selkies/desktop` 构建：它的 Dockerfile 里有 `setcap cap_sys_ptrace+ep` 一层，会在缺少 `CONFIG_EXT4_FS_SECURITY` 的内核上重新引入同样的拉取失败。本镜像只基于 `selkies/base`，并且不在层里写 file capability。
