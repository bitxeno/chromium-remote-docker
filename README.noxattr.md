# chromium-remote：Arch no-xattr 版

这是原 Arch/Hyprland/TailRemote 镜像的变体，发布在：

```text
ghcr.io/bitxeno/chromium-remote-docker:noxattr
```

它解决的问题：**镜像层里没有 `security.capability` file capabilities**，可以在 ImmortalWrt/OpenWrt 这类内核未开启 `CONFIG_EXT4_FS_SECURITY` / `CONFIG_F2FS_FS_SECURITY` 的机器上直接拉取。

## 和原 Arch 版的区别

| | 原版 `latest` | 本版 `noxattr` |
| --- | --- | --- |
| 基础 | `archlinux:base` | `archlinux:base` |
| 桌面/远程 | Hyprland + TailRemote | 相同 |
| file capabilities | 有（`/usr/bin/newgidmap`、`/usr/bin/newuidmap`，由 `shadow.install` 的 `setcap` 产生） | 无；在同一个 pacman 构建层里用 `setcap -r` 全部清除 |
| seatd | `seatd -g chromium` | `seatd -n -g chromium`，不尝试打开 VT |
| 体积 | 约 587 MB | 约 587 MB |

注意：`noxattr` 只解决“拉不下来”和“没有 VT”这两个问题。TailRemote 在 Linux 上仍需要真实 GPU：

- `/dev/dri/card*`（Hyprland/Aquamarine 需要）
- `/dev/dri/renderD*`（GBM/VA-API 需要）
- 可用的 VA-API 或 NVENC 硬件编码

没有这些条件，请改用 Ubuntu/Selkies 版。

## 使用

在 OpenWrt 上不需要本地构建：

```sh
mkdir -p /mnt/sda3/chromium-remote-noxattr
cd /mnt/sda3/chromium-remote-noxattr
curl -fsSL -o docker-compose.yml \
  https://raw.githubusercontent.com/bitxeno/chromium-remote-docker/main/docker-compose.noxattr.yml

# 按原来的方式设置 TAILREMOTE_TOKEN / BROWSE_PAIRING_CODE 等环境变量
docker compose up -d
docker compose logs -f chromium-remote
```

然后打开日志里打印的 TailRemote Viewer URL（默认端口 7442）。

也可以直接用原 `docker-compose.yml`，只覆盖镜像名：

```sh
export CHROMIUM_REMOTE_IMAGE=ghcr.io/bitxeno/chromium-remote-docker:noxattr
docker compose up -d --no-build
```

## 构建说明

`Dockerfile.noxattr` 从 `archlinux:base` 重新构建，而不是基于已有的 `latest` 再加一层 `setcap -r`。后者没有用：Docker 拉取时会先解出带 xattr 的旧层，在写 `security.capability` 时就已经失败了。

清理逻辑放在安装包的同一个 `RUN` 层末尾：

```sh
getcap -r / 2>/dev/null | cut -d' ' -f1 | while IFS= read -r f; do
    setcap -r "$f" 2>/dev/null || true
done
```

这样生成的层 tar 里不再含有 xattr；Chromium 以 `--no-sandbox` 启动，不需要 `newuidmap`/`newgidmap` 的 file capabilities。
