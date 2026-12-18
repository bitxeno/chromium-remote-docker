# syntax=docker/dockerfile:1

# Container image: Chromium + the preinstalled OpenCode Browse extension,
# rendered to a headless Hyprland output and streamed over TailRemote (LAN).
#
# There is deliberately no Browse CLI, relay, MCP bridge or agent inside the
# image. The extension connects outbound to a Browse relay running on another
# computer (or on the Docker host's loopback), where the Browse CLI and agent
# live.

FROM archlinux:base

ARG TAILREMOTE_VERSION=2.2.0
ARG TAILREMOTE_SHA256=fc80e7be0523727a157eab1d1b6b9eaa6a6a72b0306ef486bf6150908deca766
# OpenCode Browse (https://opencode.ai/product/browse) extension release pin.
# It must speak the same relay protocol as the Browse CLI on the control host.
ARG BROWSE_VERSION=0.5.1
ARG BROWSE_EXTENSION_SHA256=49a592cd3c2c6131c332da08a496aa22f1eb4f50c978e0d29960d84f96560e42
ARG EXTRA_PACKAGES=""
# Set to 1 only if pacman's seccomp sandbox fails in your build environment
# (some nested / emulated setups). Normal Linux hosts and CI keep the default.
ARG PACMAN_DISABLE_SANDBOX=0

ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    HOME=/home/chromium \
    USER=chromium \
    XDG_RUNTIME_DIR=/run/user/1000 \
    TAILREMOTE_PORT=7442 \
    TAILREMOTE_WIDTH=1920 \
    TAILREMOTE_HEIGHT=1080 \
    TAILREMOTE_REFRESH=60 \
    TAILREMOTE_SCALE=1 \
    BROWSE_RELAY_PORT=19988 \
    HYPRLAND_CONFIG=/etc/tailremote-container/hyprland.lua \
    XCURSOR_THEME=Adwaita \
    XCURSOR_SIZE=24 \
    HYPRCURSOR_SIZE=24

# The manifest "key" that pins the unpacked extension ID the Browse relay trusts.
# See docs/RESEARCH.md: the stable extension zip is the store build (no "key"),
# so we inject the public key from browse's public/manifest.json.
COPY opencode-browse/extension-manifest-key /tmp/extension-manifest-key

RUN set -eux; \
    if [ "$PACMAN_DISABLE_SANDBOX" = "1" ]; then \
        sed -i '/^\[options\]/a DisableSandbox' /etc/pacman.conf; \
    fi; \
    pacman -Syu --noconfirm --needed \
        hyprland \
        chromium \
        seatd \
        libva \
        intel-media-driver \
        libva-intel-driver \
        mesa \
        wayland \
        libpipewire \
        wl-clipboard \
        curl \
        openssl \
        jq \
        unzip \
        libnotify \
        adwaita-cursors \
        ttf-liberation \
        ttf-dejavu \
        ${EXTRA_PACKAGES}; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o /tmp/tailremote.pkg.tar.zst \
        "https://github.com/LewisOrton/tailremote/releases/download/v${TAILREMOTE_VERSION}/tailremote-${TAILREMOTE_VERSION}-1-x86_64.pkg.tar.zst"; \
    echo "${TAILREMOTE_SHA256}  /tmp/tailremote.pkg.tar.zst" | sha256sum -c -; \
    pacman -U --noconfirm /tmp/tailremote.pkg.tar.zst; \
    rm -f /tmp/tailremote.pkg.tar.zst; \
    \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o /tmp/browse-extension.zip \
        "https://github.com/anomalyco/browse/releases/download/v${BROWSE_VERSION}/browse-extension-${BROWSE_VERSION}.zip"; \
    echo "${BROWSE_EXTENSION_SHA256}  /tmp/browse-extension.zip" | sha256sum -c -; \
    test -s /tmp/extension-manifest-key; \
    test "$(base64 -d /tmp/extension-manifest-key | sha256sum | cut -c1-32 | tr '0123456789abcdef' 'abcdefghijklmnop')" = "afeafocngkodbmaipcngoamamfmekgfo"; \
    mkdir -p /opt/opencode-browse/extension; \
    unzip -q /tmp/browse-extension.zip -d /opt/opencode-browse/extension; \
    jq -e --arg version "${BROWSE_VERSION}" '.version == $version and .key == null' \
        /opt/opencode-browse/extension/manifest.json >/dev/null; \
    jq --rawfile key /tmp/extension-manifest-key \
        '. + {key: ($key | rtrimstr("\n"))}' \
        /opt/opencode-browse/extension/manifest.json > /tmp/extension-manifest.json; \
    mv /tmp/extension-manifest.json /opt/opencode-browse/extension/manifest.json; \
    chown -R root:root /opt/opencode-browse; \
    chmod -R a+rX,go-w /opt/opencode-browse; \
    \
    pacman -R --noconfirm unzip; \
    pacman -Scc --noconfirm; \
    rm -rf /var/cache/pacman/pkg/* /var/lib/pacman/sync/* /tmp/*; \
    groupadd --gid 1000 chromium; \
    useradd --uid 1000 --gid 1000 --home-dir /home/chromium --create-home --shell /bin/bash chromium; \
    mkdir -p /etc/tailremote-container

COPY rootfs/ /
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/session.sh \
    && chmod 0644 /etc/tailremote-container/hyprland.lua \
    && chown -R 1000:1000 /home/chromium

STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
