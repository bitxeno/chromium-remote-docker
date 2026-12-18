#!/usr/bin/bash
# Root entrypoint: validate configuration/GPU devices, start seatd, then drop
# privileges to uid/gid 1000 (chromium) and hand over to session.sh.
set -Eeuo pipefail

log() { printf '[entrypoint] %s\n' "$*" >&2; }
die() { printf '[entrypoint] ERROR: %s\n' "$*" >&2; exit 1; }

if [[ "$(id -u)" -ne 0 ]]; then
    die "entrypoint.sh must start as root (it starts seatd and then drops privileges to uid 1000)"
fi

# ---------------------------------------------------------------------------
# Environment defaults + validation. Values are read by session.sh and the
# Hyprland Lua config, so reject anything malformed before starting anything.
# ---------------------------------------------------------------------------
export TAILREMOTE_PORT="${TAILREMOTE_PORT:-7442}"
export TAILREMOTE_WIDTH="${TAILREMOTE_WIDTH:-1920}"
export TAILREMOTE_HEIGHT="${TAILREMOTE_HEIGHT:-1080}"
export TAILREMOTE_REFRESH="${TAILREMOTE_REFRESH:-60}"
export TAILREMOTE_SCALE="${TAILREMOTE_SCALE:-1}"
# Optional pairing hint for a Browse relay running on the Docker host's
# loopback (network_mode: host). The extension only honours
# relay-pairing.json when it targets 127.0.0.1; remote relays are paired from
# the extension settings UI instead.
export BROWSE_RELAY_PORT="${BROWSE_RELAY_PORT:-19988}"
BROWSE_PAIRING_CODE_RAW="${BROWSE_PAIRING_CODE:-}"

validate_port() {
    local name="$1" value="$2"
    if [[ ! "$value" =~ ^[1-9][0-9]*$ ]] || (( value < 1 || value > 65535 )); then
        die "${name} must be a TCP port between 1 and 65535 (got '${value}')"
    fi
}

validate_int_range() {
    local name="$1" value="$2" min="$3" max="$4"
    if [[ ! "$value" =~ ^[1-9][0-9]*$ ]] || (( value < min || value > max )); then
        die "${name} must be an integer between ${min} and ${max} (got '${value}')"
    fi
}

validate_port TAILREMOTE_PORT "$TAILREMOTE_PORT"
# The extension only accepts these relay ports in relay-pairing.json
# (protocol list: 19988 and 19990-19997).
if [[ ! "$BROWSE_RELAY_PORT" =~ ^(19988|1999[0-7])$ ]]; then
    die "BROWSE_RELAY_PORT must be one of 19988 or 19990-19997 (the ports the Browse extension accepts) (got '${BROWSE_RELAY_PORT}')"
fi
validate_int_range TAILREMOTE_WIDTH "$TAILREMOTE_WIDTH" 320 15360
validate_int_range TAILREMOTE_HEIGHT "$TAILREMOTE_HEIGHT" 200 8640
validate_int_range TAILREMOTE_REFRESH "$TAILREMOTE_REFRESH" 1 240

# Optional one-time pairing code printed by `browse pair` on the control host.
# Accept the display form (lowercase, spaces or dashes) and normalise it to
# 8 Crockford base32 characters.
BROWSE_PAIRING_CODE="$(printf '%s' "$BROWSE_PAIRING_CODE_RAW" | tr -d ' -' | tr '[:lower:]' '[:upper:]')"
if [[ -n "$BROWSE_PAIRING_CODE" ]] && [[ ! "$BROWSE_PAIRING_CODE" =~ ^[0-9A-HJKMNP-TV-Z]{8}$ ]]; then
    die "BROWSE_PAIRING_CODE must be an 8-character Browse pairing code (Crockford base32, e.g. ABCD-EFGH)"
fi
export BROWSE_PAIRING_CODE

# A loopback relay on the Docker host shares the host network namespace with
# TailRemote, so the two ports must not collide.
if [[ -n "$BROWSE_PAIRING_CODE" && "$TAILREMOTE_PORT" == "$BROWSE_RELAY_PORT" ]]; then
    die "TAILREMOTE_PORT and BROWSE_RELAY_PORT must be different when BROWSE_PAIRING_CODE is set (both are '${BROWSE_RELAY_PORT}')"
fi

if [[ ! "$TAILREMOTE_SCALE" =~ ^(0|[1-9][0-9]*)(\.[0-9]+)?$ ]] \
    || ! awk -v s="$TAILREMOTE_SCALE" 'BEGIN { exit !(s >= 0.25 && s <= 4) }'; then
    die "TAILREMOTE_SCALE must be a number between 0.25 and 4 (got '${TAILREMOTE_SCALE}')"
fi

if [[ -n "${AQ_DRM_DEVICES:-}" ]]; then
    IFS=':' read -r -a aq_paths <<< "$AQ_DRM_DEVICES"
    for d in "${aq_paths[@]}"; do
        [[ -n "$d" ]] || continue
        [[ -e "$d" ]] || log "WARNING: AQ_DRM_DEVICES entry '${d}' does not exist in this container"
    done
fi

# ---------------------------------------------------------------------------
# GPU / DRM device checks. Hyprland (Aquamarine 0.16) cannot start from a bare
# render node: its DRM backend only enumerates /dev/dri/card[0-9]*, and its
# GBM allocator needs a DRM backend. We therefore require both a card node
# and a render node. See docs/RESEARCH.md.
# ---------------------------------------------------------------------------
shopt -s nullglob
cards=()
renders=()
for d in /dev/dri/card*; do
    [[ -c "$d" && "$(basename "$d")" =~ ^card[0-9]+$ ]] && cards+=("$d")
done
for d in /dev/dri/renderD*; do
    [[ -c "$d" && "$(basename "$d")" =~ ^renderD[0-9]+$ ]] && renders+=("$d")
done

if (( ${#cards[@]} == 0 || ${#renders[@]} == 0 )); then
    cat >&2 <<EOF
[entrypoint] ERROR: no usable DRM GPU found in /dev/dri
[entrypoint]
[entrypoint]   card nodes:   ${cards[*]:-<none>}
[entrypoint]   render nodes: ${renders[*]:-<none>}
[entrypoint]
[entrypoint] TailRemote on Linux only encodes with a real GPU (VA-API or NVENC) and
[entrypoint] its compositor (Hyprland/Aquamarine) needs a DRM card node plus a render
[entrypoint] node. Both are required, so a renderD* node alone is not enough.
[entrypoint]
[entrypoint] Requirements:
[entrypoint]   - a Linux host with an Intel/AMD/NVIDIA GPU and a working DRM driver
[entrypoint]   - the container started with GPU access, e.g. in compose:
[entrypoint]       devices:
[entrypoint]         - /dev/dri:/dev/dri
[entrypoint]   - Docker Desktop for macOS/Windows cannot pass through /dev/dri
[entrypoint]
[entrypoint] On the host, \`ls -l /dev/dri\` should list card0 (or similar) and renderD128.
EOF
    exit 1
fi

log "DRM devices: card=[${cards[*]}] render=[${renders[*]}]"

# ---------------------------------------------------------------------------
# Runtime directories and ownership
# ---------------------------------------------------------------------------
install -d -m 0700 -o 1000 -g 1000 /run/user/1000
install -d -m 0755 -o 1000 -g 1000 /home/chromium
install -d -m 0755 -o 1000 -g 1000 \
    /home/chromium/.cache \
    /home/chromium/.config \
    /home/chromium/.cache/tailremote-container \
    /home/chromium/.config/tailremote-container

# ---------------------------------------------------------------------------
# Supplementary groups: uid 1000 keeps gid 1000 plus the owning groups of all
# GPU device nodes (so /dev/dri/card*, renderD*, /dev/nvidia* are readable
# regardless of host GIDs) and any extra groups granted to root (group_add).
# ---------------------------------------------------------------------------
gids="1000"
add_gid() {
    case ",${gids}," in
        *",$1,"*) ;;
        *) gids="${gids},$1" ;;
    esac
}

for g in $(id -G); do
    [[ "$g" == "0" ]] || add_gid "$g"
done
for dev in /dev/dri/card[0-9]* /dev/dri/renderD[0-9]* /dev/nvidia[0-9]* /dev/nvidiactl /dev/nvidia-uvm /dev/nvidia-uvm-tools /dev/nvidia-caps/*; do
    [[ -c "$dev" ]] || continue
    add_gid "$(stat -c '%g' "$dev")"
done
log "Supplementary GIDs for uid 1000: ${gids}"

# ---------------------------------------------------------------------------
# seatd (libseat backend for Hyprland). It must run as root; the socket is
# owned by group 'chromium' (gid 1000). If another compositor already holds
# DRM master on a card node, seatd logs an error for that node and continues.
# ---------------------------------------------------------------------------
export SEATD_SOCK=/run/seatd.sock
export LIBSEAT_BACKEND=seatd
rm -f "$SEATD_SOCK"

/usr/bin/seatd -g chromium -l info &
SEATD_PID=$!
export SEATD_PID

for _ in $(seq 1 50); do
    if [[ -S "$SEATD_SOCK" ]]; then
        break
    fi
    if ! kill -0 "$SEATD_PID" 2>/dev/null; then
        die "seatd exited before creating ${SEATD_SOCK}"
    fi
    sleep 0.1
done
[[ -S "$SEATD_SOCK" ]] || die "seatd did not create ${SEATD_SOCK} in time"
log "seatd is listening on ${SEATD_SOCK}"

# ---------------------------------------------------------------------------
# Drop privileges and exec the user session (replaces this shell; session.sh
# inherits SEATD_PID and cleans it up on exit).
# ---------------------------------------------------------------------------
if [[ -n "$BROWSE_PAIRING_CODE" ]]; then
    log "Starting LAN-mode session as uid 1000 (TailRemote :${TAILREMOTE_PORT}, Browse pairing hint for 127.0.0.1:${BROWSE_RELAY_PORT})"
else
    log "Starting LAN-mode session as uid 1000 (TailRemote :${TAILREMOTE_PORT}, Browse extension unpaired)"
fi
exec setpriv \
    --reuid=1000 \
    --regid=1000 \
    --groups="$gids" \
    --inh-caps=-all \
    --no-new-privs \
    -- \
    env \
        HOME=/home/chromium \
        USER=chromium \
        LOGNAME=chromium \
        XDG_RUNTIME_DIR=/run/user/1000 \
        /usr/local/bin/session.sh
