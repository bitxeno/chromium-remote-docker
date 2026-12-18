#!/usr/bin/bash
# Ubuntu/Selkies variant entrypoint.
#
# Prepare the OpenCode Browse extension (including the optional one-time
# pairing hint), validate the small set of settings this image owns, then hand
# over to the Selkies base image entrypoint. Chrome itself is started from
# /etc/xdg/openbox/autostart once Selkies has brought up its X11 framebuffer.
set -Eeuo pipefail

log() { printf '[chromium-remote] %s\n' "$*" >&2; }
die() { printf '[chromium-remote] ERROR: %s\n' "$*" >&2; exit 1; }

# The Selkies base image runs the session as uid 1000. Still cope with being
# started as root so PUID-style wrappers and `docker exec -u 0` keep working.
if [[ "$(id -u)" -eq 0 ]]; then
    chown -R 1000:1000 /config 2>/dev/null || true
    exec setpriv \
        --reuid=1000 --regid=1000 --groups=1000 \
        --inh-caps=-all --no-new-privs -- \
        env HOME=/config USER=ubuntu LOGNAME=ubuntu \
        /usr/local/bin/entrypoint.sh "$@"
fi

export HOME="${HOME:-/config}"
export USER="${USER:-ubuntu}"
export LOGNAME="${LOGNAME:-ubuntu}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/runtime-ubuntu}"

export BROWSE_RELAY_PORT="${BROWSE_RELAY_PORT:-19988}"
BROWSE_PAIRING_CODE_RAW="${BROWSE_PAIRING_CODE:-}"

if [[ ! "$BROWSE_RELAY_PORT" =~ ^(19988|1999[0-7])$ ]]; then
    die "BROWSE_RELAY_PORT must be one of 19988 or 19990-19997 (got '$BROWSE_RELAY_PORT')"
fi

BROWSE_PAIRING_CODE="$(printf '%s' "$BROWSE_PAIRING_CODE_RAW" | tr -d ' -' | tr '[:lower:]' '[:upper:]')"
if [[ -n "$BROWSE_PAIRING_CODE" ]] && [[ ! "$BROWSE_PAIRING_CODE" =~ ^[0-9A-HJKMNP-TV-Z]{8}$ ]]; then
    die "BROWSE_PAIRING_CODE must be an 8-character Crockford base32 code (e.g. ABCD-EFGH)"
fi
export BROWSE_PAIRING_CODE

# Selkies enables HTTP basic auth by default and refuses to start without a
# password. Fail here with a clear message instead of a crash loop.
if [[ "${SELKIES_ENABLE_BASIC_AUTH:-true}" != "false" ]] \
    && [[ -z "${SELKIES_BASIC_AUTH_PASSWORD:-${PASSWORD:-${PASSWD:-}}}" ]] \
    && [[ -z "${SELKIES_BASIC_AUTH_PASSWORD_FILE:-}" ]]; then
    die "set SELKIES_BASIC_AUTH_PASSWORD (or PASSWORD), or set SELKIES_ENABLE_BASIC_AUTH=false to serve without a login"
fi

SRC="${BROWSE_EXTENSION_DIR:-/opt/opencode-browse/extension}"
DST="${CR_EXTENSION_DIR:-$HOME/.config/chromium-remote/extension}"
[[ -f "$SRC/manifest.json" ]] || die "Browse extension not found at $SRC"

mkdir -p "$DST" "$HOME/.cache/chromium-remote" "${CHROMIUM_USER_DATA_DIR:-$HOME/.config/chromium}"
cp -a "$SRC/." "$DST/"

if [[ -n "$BROWSE_PAIRING_CODE" ]]; then
    ( umask 077; printf '{"code":"%s","port":%s}\n' \
        "$BROWSE_PAIRING_CODE" "$BROWSE_RELAY_PORT" > "$DST/relay-pairing.json" )
    log "Browse pairing hint written for 127.0.0.1:${BROWSE_RELAY_PORT} (code expires after 10 minutes; with bridge networking this only reaches a relay inside this container)"
else
    rm -f "$DST/relay-pairing.json"
    log "No Browse pairing hint; pair the extension from its settings UI"
fi

log "Handing over to Selkies (X11 framebuffer, WebRTC on :${SELKIES_PORT:-3000})"
exec /etc/container-entrypoint.sh "$@"
