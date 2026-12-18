#!/usr/bin/bash
# Started by the Selkies window manager through /etc/xdg/openbox/autostart,
# i.e. only after the X11 framebuffer is ready. Runs as uid 1000.
set -Eeuo pipefail

LOG_DIR="${HOME:-/config}/.cache/chromium-remote"
mkdir -p "$LOG_DIR"
exec >>"$LOG_DIR/chromium.log" 2>&1

log() { printf '[chromium-remote] %s\n' "$*"; }

EXT_DIR="${CR_EXTENSION_DIR:-$HOME/.config/chromium-remote/extension}"
USER_DATA_DIR="${CHROMIUM_USER_DATA_DIR:-$HOME/.config/chromium}"
[[ -f "$EXT_DIR/manifest.json" ]] || { log "ERROR: extension missing at $EXT_DIR"; exit 1; }

# Selkies' X11 backend uses DISPLAY=:20 by default. Wait for the socket so a
# slow-starting framebuffer does not make Chrome exit before it can connect.
display_no="${DISPLAY:-:20}"
display_no="${display_no#*:}"
display_no="${display_no%%.*}"
for _ in $(seq 1 100); do
    [[ -S "/tmp/.X11-unix/X${display_no}" ]] && break
    sleep 0.1
done

W="${TAILREMOTE_WIDTH:-1920}"
H="${TAILREMOTE_HEIGHT:-1080}"

log "Starting Google Chrome on ${DISPLAY:-:20} with Browse extension ${EXT_DIR}"
exec google-chrome \
    --no-sandbox \
    --disable-dev-shm-usage \
    --password-store=basic \
    --no-first-run \
    --no-default-browser-check \
    --hide-crash-restore-bubble \
    --ozone-platform=x11 \
    --user-data-dir="$USER_DATA_DIR" \
    --load-extension="$EXT_DIR" \
    --disable-features=DisableLoadExtensionCommandLineSwitch \
    --window-size="${W},${H}" \
    --start-maximized
