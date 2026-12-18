#!/usr/bin/bash
# User session (uid 1000): Hyprland + a named headless output TAILREMOTE +
# Chromium (with the OpenCode Browse extension) + TailRemote host. The Browse
# relay and the agent live on another computer; the extension connects out to
# that relay. Runs as PID 1 after entrypoint.sh execs setpriv.
set -Eeuo pipefail

log() { printf '[session] %s\n' "$*"; }

export HOME="${HOME:-/home/chromium}"
export USER="${USER:-chromium}"
export LOGNAME="${LOGNAME:-chromium}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/1000}"

export TAILREMOTE_PORT="${TAILREMOTE_PORT:-7442}"
export TAILREMOTE_WIDTH="${TAILREMOTE_WIDTH:-1920}"
export TAILREMOTE_HEIGHT="${TAILREMOTE_HEIGHT:-1080}"
export TAILREMOTE_REFRESH="${TAILREMOTE_REFRESH:-60}"
export TAILREMOTE_SCALE="${TAILREMOTE_SCALE:-1}"

export BROWSE_RELAY_PORT="${BROWSE_RELAY_PORT:-19988}"

W="$TAILREMOTE_WIDTH"
H="$TAILREMOTE_HEIGHT"
FPS="$TAILREMOTE_REFRESH"
SCALE="$TAILREMOTE_SCALE"
OUTPUT_NAME="TAILREMOTE"
HYPRLAND_CFG="${HYPRLAND_CONFIG:-/etc/tailremote-container/hyprland.lua}"
STATE_DIR="$HOME/.config/tailremote-container"
LOG_DIR="$HOME/.cache/tailremote-container"
CHROMIUM_LOG="$LOG_DIR/chromium.log"
HYPR_STDOUT_LOG="$LOG_DIR/hyprland-stdout.log"
BROWSE_EXT_SRC="${BROWSE_EXTENSION_DIR:-/opt/opencode-browse/extension}"
BROWSE_EXT_DIR="$STATE_DIR/extension"

mkdir -p "$LOG_DIR" "$STATE_DIR"

# Wayland / Hyprland environment
export XDG_SESSION_TYPE=wayland
export XDG_CURRENT_DESKTOP=Hyprland
export XDG_SESSION_DESKTOP=Hyprland
export LIBSEAT_BACKEND=seatd
export SEATD_SOCK=/run/seatd.sock
export HYPRLAND_NO_SD_NOTIFY=1
export HYPRLAND_NO_SD_VARS=1
export HYPRLAND_NO_CRASHREPORTER=1
# Allows Aquamarine to open connector-less DRM devices (e.g. some vGPUs).
# It does NOT make render-node-only setups work; a card node is still required.
export AQ_NO_KMS_REQUIREMENT="${AQ_NO_KMS_REQUIREMENT:-1}"
# An explicitly empty AQ_DRM_DEVICES makes Aquamarine select zero GPUs.
if [[ -z "${AQ_DRM_DEVICES:-}" ]]; then
    unset AQ_DRM_DEVICES || true
fi
unset HYPRLAND_INSTANCE_SIGNATURE WAYLAND_DISPLAY || true

# NVIDIA container toolkit defaults (respected only when an NVIDIA device is
# injected; user-provided values win).
if [[ -e /dev/nvidiactl ]]; then
    export GBM_BACKEND="${GBM_BACKEND:-nvidia-drm}"
    export __GLX_VENDOR_LIBRARY_NAME="${__GLX_VENDOR_LIBRARY_NAME:-nvidia}"
    export LIBVA_DRIVER_NAME="${LIBVA_DRIVER_NAME:-nvidia}"
fi

# Remove stale runtime state left over from an earlier run in this container.
rm -rf "$XDG_RUNTIME_DIR/hypr"
find "$XDG_RUNTIME_DIR" -maxdepth 1 \( -name 'wayland-*' -o -name '.X*-lock' \) -delete 2>/dev/null || true

# ---------------------------------------------------------------------------
# Hyprland
# ---------------------------------------------------------------------------
start_hyprland() {
    log "Starting Hyprland with ${HYPRLAND_CFG}"
    : > "$HYPR_STDOUT_LOG"
    Hyprland --config "$HYPRLAND_CFG" >>"$HYPR_STDOUT_LOG" 2>&1 &
    HYPRLAND_PID=$!

    local sig="" sock=""
    for _ in $(seq 1 300); do
        if ! kill -0 "$HYPRLAND_PID" 2>/dev/null; then
            log "ERROR: Hyprland exited during startup"
            dump_hyprland_logs
            exit 1
        fi
        sig="$(find "$XDG_RUNTIME_DIR/hypr" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | head -n1 || true)"
        if [[ -n "$sig" && -S "$XDG_RUNTIME_DIR/hypr/$sig/.socket.sock" ]]; then
            sock="$XDG_RUNTIME_DIR/hypr/$sig/.socket.sock"
            break
        fi
        sleep 0.1
    done

    if [[ -z "$sock" ]]; then
        log "ERROR: Hyprland did not create its IPC socket within 30s"
        dump_hyprland_logs
        exit 1
    fi

    export HYPRLAND_INSTANCE_SIGNATURE="$sig"

    # Wait for the Wayland socket (usually wayland-1) and hyprctl readiness.
    local ws=""
    for _ in $(seq 1 100); do
        ws="$(find "$XDG_RUNTIME_DIR" -maxdepth 1 -type s -name 'wayland-*' -printf '%f\n' 2>/dev/null | sort | head -n1 || true)"
        if [[ -n "$ws" ]] && hyprctl -j version >/dev/null 2>&1; then
            export WAYLAND_DISPLAY="$ws"
            break
        fi
        sleep 0.1
    done
    if [[ -z "${WAYLAND_DISPLAY:-}" ]]; then
        log "ERROR: Hyprland Wayland socket / IPC did not become ready"
        dump_hyprland_logs
        exit 1
    fi
    log "Hyprland ready (instance=${HYPRLAND_INSTANCE_SIGNATURE}, wayland=${WAYLAND_DISPLAY})"
}

dump_hyprland_logs() {
    local f
    for f in "$XDG_RUNTIME_DIR"/hypr/*/hyprland.log "$HYPR_STDOUT_LOG"; do
        [[ -f "$f" && -s "$f" ]] || continue
        log "----- tail of $f -----"
        tail -n 40 "$f" >&2 || true
    done
    cat >&2 <<'EOF'
[session] Hyprland did not start. Common causes on a Linux GPU host:
[session]   * the GPU driver is not available in the container (check /dev/dri and dmesg)
[session]   * /dev/dri/card* is present but unusable by seatd (another compositor holds it)
[session]   * NVIDIA: start the container with the nvidia runtime (see README)
[session]   * multi-GPU: set AQ_DRM_DEVICES=/dev/dri/cardN for the GPU that can modeset
EOF
}

# Apply the requested mode to TAILREMOTE (Lua monitor rule API).
apply_output_rule() {
    hyprctl eval "hl.monitor({ output = \"${OUTPUT_NAME}\", disabled = false, mode = \"${W}x${H}@${FPS}\", position = \"0x0\", scale = ${SCALE} })" >/dev/null 2>&1 || true
}

# Count TAILREMOTE entries that are enabled and at the requested mode/scale.
tailremote_mode_ok() {
    hyprctl -j monitors all 2>/dev/null | jq -e \
        --arg name "$OUTPUT_NAME" --arg w "$W" --arg h "$H" --arg sc "$SCALE" '
        any(.[]; .name == $name and .disabled != true
            and .width == ($w | tonumber)
            and .height == ($h | tonumber)
            and (((.scale - ($sc | tonumber)) | fabs) < 0.01))
    ' >/dev/null 2>&1
}

output_exists() {
    hyprctl -j monitors all 2>/dev/null | jq -e --arg name "$OUTPUT_NAME" \
        'any(.[]; .name == $name)' >/dev/null 2>&1
}

disable_other_outputs() {
    local json mon
    json="$(hyprctl -j monitors all 2>/dev/null || true)"
    [[ -n "$json" ]] || return 0
    while IFS= read -r mon; do
        [[ "$mon" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        [[ "$mon" == "$OUTPUT_NAME" ]] && continue
        log "Disabling extra output: ${mon}"
        hyprctl eval "hl.monitor({ output = \"${mon}\", disabled = true })" >/dev/null 2>&1 || true
    done < <(jq -r --arg name "$OUTPUT_NAME" \
        '.[] | select(.name != $name and .disabled != true) | .name' <<<"$json" 2>/dev/null || true)
}

setup_output() {
    log "Creating headless output ${OUTPUT_NAME} (${W}x${H}@${FPS}, scale ${SCALE})"
    if ! output_exists; then
        hyprctl output create headless "$OUTPUT_NAME" >/dev/null 2>&1 || true
    fi

    local ok=0
    for attempt in $(seq 1 50); do
        if tailremote_mode_ok; then
            ok=1
            break
        fi
        # The Lua config already has a TAILREMOTE rule; re-apply it explicitly
        # as a safety net if the output came up with a different mode/scale.
        if (( attempt == 10 || attempt == 25 || attempt == 40 )); then
            apply_output_rule
        fi
        sleep 0.1
    done

    if (( ok == 0 )); then
        log "ERROR: ${OUTPUT_NAME} output did not reach ${W}x${H}@${FPS} (scale ${SCALE})"
        hyprctl monitors all >&2 || true
        dump_hyprland_logs
        exit 1
    fi

    disable_other_outputs
    # Put the workspace focus on TAILREMOTE so Chromium opens there.
    hyprctl eval "hl.dispatch(hl.dsp.focus({ monitor = \"${OUTPUT_NAME}\" }))" >/dev/null 2>&1 || true
    log "${OUTPUT_NAME} is active"
}

# Keep the environment stable for the lifetime of the session: recreate
# TAILREMOTE if TailRemote (or anything else) removes it, and disable any
# other output that appears later (e.g. Hyprland's FALLBACK or a hotplugged
# connector). Do NOT re-apply the mode on every tick, so resolution changes
# made from the TailRemote UI persist.
monitor_guard() {
    local json mon
    while kill -0 "$HYPRLAND_PID" 2>/dev/null; do
        json="$(hyprctl -j monitors all 2>/dev/null || true)"
        if [[ -n "$json" ]]; then
            if ! jq -e --arg name "$OUTPUT_NAME" 'any(.[]; .name == $name)' <<<"$json" >/dev/null 2>&1; then
                log "${OUTPUT_NAME} output is missing; recreating it"
                hyprctl output create headless "$OUTPUT_NAME" >/dev/null 2>&1 || true
                sleep 0.3
                json="$(hyprctl -j monitors all 2>/dev/null || true)"
            fi
            while IFS= read -r mon; do
                [[ "$mon" =~ ^[A-Za-z0-9._-]+$ ]] || continue
                [[ "$mon" == "$OUTPUT_NAME" ]] && continue
                log "Disabling extra output: ${mon}"
                hyprctl eval "hl.monitor({ output = \"${mon}\", disabled = true })" >/dev/null 2>&1 || true
            done < <(jq -r --arg name "$OUTPUT_NAME" \
                '.[] | select(.name != $name and .disabled != true) | .name' <<<"$json" 2>/dev/null || true)
        fi
        sleep 2
    done
}

# ---------------------------------------------------------------------------
# OpenCode Browse extension (relay lives on the control computer)
# ---------------------------------------------------------------------------
prepare_browse_extension() {
    if [[ ! -f "$BROWSE_EXT_SRC/manifest.json" ]]; then
        log "ERROR: OpenCode Browse extension not found at ${BROWSE_EXT_SRC}"
        exit 1
    fi
    log "Preparing OpenCode Browse extension in ${BROWSE_EXT_DIR}"
    rm -rf "$BROWSE_EXT_DIR"
    mkdir -p "$BROWSE_EXT_DIR"
    cp -a "$BROWSE_EXT_SRC/." "$BROWSE_EXT_DIR/"

    # Optional automatic pairing hint for a relay on this host's loopback.
    # The extension ignores relay-pairing.json unless it is configured for
    # 127.0.0.1, so this only covers the `network_mode: host` control-host
    # case. With a remote relay the first pairing is done in the extension
    # settings UI (address + one-time code).
    local code="${BROWSE_PAIRING_CODE:-}"
    if [[ -z "$code" ]]; then
        log "No Browse pairing hint; pair the extension from its settings UI (or set BROWSE_PAIRING_CODE)"
        return 0
    fi
    code="$(printf '%s' "$code" | tr -d ' -' | tr '[:lower:]' '[:upper:]')"
    if [[ ! "$code" =~ ^[0-9A-HJKMNP-TV-Z]{8}$ ]]; then
        log "ERROR: BROWSE_PAIRING_CODE must be an 8-character Browse pairing code"
        exit 1
    fi
    if [[ ! "$BROWSE_RELAY_PORT" =~ ^(19988|1999[0-7])$ ]]; then
        log "ERROR: BROWSE_RELAY_PORT must be one of 19988 or 19990-19997 (the ports the Browse extension accepts)"
        exit 1
    fi
    ( umask 077; printf '{"code":"%s","port":%s}\n' "$code" "$BROWSE_RELAY_PORT" > "$BROWSE_EXT_DIR/relay-pairing.json" )
    log "Browse pairing hint written for 127.0.0.1:${BROWSE_RELAY_PORT} (one-time code expires after 10 minutes)"
}

# ---------------------------------------------------------------------------
# Chromium (restarted if it exits while Hyprland is alive)
# ---------------------------------------------------------------------------
start_chromium_supervisor() {
    : > "$CHROMIUM_LOG"
    rm -f "$LOG_DIR/chromium.pid"
    (
        while kill -0 "$HYPRLAND_PID" 2>/dev/null; do
            log "Starting Chromium (window ${W}x${H}, log: ${CHROMIUM_LOG})"
            chromium \
                --no-sandbox \
                --disable-dev-shm-usage \
                --ozone-platform=wayland \
                --password-store=basic \
                --no-first-run \
                --no-default-browser-check \
                --hide-crash-restore-bubble \
                --user-data-dir="$HOME/.config/chromium" \
                --load-extension="$BROWSE_EXT_DIR" \
                --disable-features=DisableLoadExtensionCommandLineSwitch \
                --window-size="${W},${H}" \
                --start-maximized \
                >>"$CHROMIUM_LOG" 2>&1 &
            local cpid=$!
            echo "$cpid" > "$LOG_DIR/chromium.pid"
            local rc=0
            wait "$cpid" || rc=$?
            rm -f "$LOG_DIR/chromium.pid"
            kill -0 "$HYPRLAND_PID" 2>/dev/null || break
            log "Chromium exited with status ${rc}; restarting in 2s"
            sleep 2
        done
    ) &
    CHROMIUM_SUP_PID=$!
}

# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------
cleanup() {
    local code=$?
    trap - EXIT INT TERM
    log "Shutting down (exit ${code})"

    local chromium_pid=""
    [[ -s "$LOG_DIR/chromium.pid" ]] && chromium_pid="$(cat "$LOG_DIR/chromium.pid" 2>/dev/null || true)"

    [[ -n "${TAILREMOTE_PID:-}" ]] && kill -TERM "$TAILREMOTE_PID" 2>/dev/null || true
    [[ -n "${GUARD_PID:-}" ]] && kill -TERM "$GUARD_PID" 2>/dev/null || true
    [[ -n "${CHROMIUM_SUP_PID:-}" ]] && kill -TERM "$CHROMIUM_SUP_PID" 2>/dev/null || true
    [[ -n "$chromium_pid" ]] && kill -TERM "$chromium_pid" 2>/dev/null || true
    pkill -TERM -x chromium 2>/dev/null || true
    [[ -n "${HYPRLAND_PID:-}" ]] && kill -TERM "$HYPRLAND_PID" 2>/dev/null || true

    local i alive p
    for i in $(seq 1 30); do
        alive=0
        for p in "${TAILREMOTE_PID:-}" "${GUARD_PID:-}" "${CHROMIUM_SUP_PID:-}" "${HYPRLAND_PID:-}" "$chromium_pid"; do
            [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null && alive=1
        done
        pgrep -x chromium >/dev/null 2>&1 && alive=1
        (( alive == 0 )) && break
        sleep 0.1
    done

    [[ -n "${TAILREMOTE_PID:-}" ]] && kill -KILL "$TAILREMOTE_PID" 2>/dev/null || true
    [[ -n "${GUARD_PID:-}" ]] && kill -KILL "$GUARD_PID" 2>/dev/null || true
    [[ -n "${CHROMIUM_SUP_PID:-}" ]] && kill -KILL "$CHROMIUM_SUP_PID" 2>/dev/null || true
    [[ -n "$chromium_pid" ]] && kill -KILL "$chromium_pid" 2>/dev/null || true
    pkill -KILL -x chromium 2>/dev/null || true
    [[ -n "${HYPRLAND_PID:-}" ]] && kill -KILL "$HYPRLAND_PID" 2>/dev/null || true
    if [[ -n "${SEATD_PID:-}" ]]; then
        kill -TERM "$SEATD_PID" 2>/dev/null || true
    fi
    wait 2>/dev/null || true
    exit "$code"
}
trap cleanup EXIT
trap 'exit 0' TERM
trap 'exit 130' INT

# ---------------------------------------------------------------------------
# Start everything
# ---------------------------------------------------------------------------
start_hyprland
setup_output

monitor_guard &
GUARD_PID=$!

prepare_browse_extension

start_chromium_supervisor

token="${TAILREMOTE_TOKEN:-}"
if [[ -z "$token" ]]; then
    token_file="$HOME/.config/tailremote-container/token"
    if [[ -s "$token_file" ]]; then
        token="$(tr -d '\r\n' < "$token_file")"
    else
        token="$(openssl rand -hex 16)"
        ( umask 077; printf '%s' "$token" > "$token_file" )
    fi
fi
log "Starting TailRemote in LAN mode on 0.0.0.0:${TAILREMOTE_PORT} (viewer URL and token are printed below)"
tailremote up --direct --token "$token" --port "$TAILREMOTE_PORT" --headless &
TAILREMOTE_PID=$!

rc=0
wait -n "$TAILREMOTE_PID" "$HYPRLAND_PID" || rc=$?
if ! kill -0 "$HYPRLAND_PID" 2>/dev/null; then
    log "Hyprland exited; stopping session"
    dump_hyprland_logs
    [[ "$rc" == "0" ]] && rc=1
elif ! kill -0 "$TAILREMOTE_PID" 2>/dev/null; then
    log "TailRemote exited with status ${rc}; stopping session"
    [[ "$rc" == "0" ]] && rc=1
else
    log "A required process exited with status ${rc}; stopping session"
    [[ "$rc" == "0" ]] && rc=1
fi
exit "$rc"
