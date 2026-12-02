# shellcheck shell=bash
# shellcheck disable=SC2034  # ENV_USED / KNOWN_PSK / SUDO are read by the sourcing script
# lib/common.sh - shared helpers for wifi.sh.
# This file is *sourced*, never executed.
#
# Secrets live in .env.local (gitignored), see .env.example.

COMMON_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(dirname "$COMMON_DIR")

# Set by the sourcing script (wifi.sh) before any of these helpers run.
IFACE=${IFACE:-}

: "${WAIT:=60}"
# nmcli only accepts --wait 0..60; anything else silently misbehaves.
case "$WAIT" in ''|*[!0-9]*) WAIT=60 ;; esac
{ [ "$WAIT" -ge 1 ] && [ "$WAIT" -le 60 ]; } 2>/dev/null || WAIT=60
LOG_DIR="$ROOT_DIR/logs"

# ------------------------------------------------------------------ utilities
log() { mkdir -p "$LOG_DIR"; printf '[%s] %s\n' "$(date '+%F %T')" "$*" >>"${LOG:-$LOG_DIR/default.log}" 2>/dev/null; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

trim() {
    local v=$1
    v=${v#"${v%%[![:space:]]*}"}
    printf '%s' "${v%"${v##*[![:space:]]}"}"
}

band_of() {
    local f=${1%% *}; f=${f:-0}
    if   [ "$f" -ge 5925 ] 2>/dev/null; then echo 6
    elif [ "$f" -ge 4900 ] 2>/dev/null; then echo 5
    else echo 2.4; fi
}

# ------------------------------------------------------------------ env file
# Lookup order: $ENV_FILE, .env.local, .env.
load_env() {
    local -a cands=()
    local f
    ENV_USED=''
    [ -n "${ENV_FILE:-}" ] && cands+=("$ENV_FILE")
    cands+=("$ROOT_DIR/.env.local" "$ROOT_DIR/.env")
    for f in "${cands[@]}"; do
        [ -r "$f" ] || continue
        set +u
        # shellcheck disable=SC1090
        . "$f"
        local rc=$?
        set -u
        [ "$rc" -eq 0 ] || die "failed to parse $f"
        ENV_USED=$f
        return 0
    done
    return 1
}

# Seed .env.local from .env.example (never overwrites, keeps it 0600).
env_init() {
    local src="$ROOT_DIR/.env.example" dst="$ROOT_DIR/.env.local"
    [ -r "$src" ] || die "missing $src"
    if [ -e "$dst" ]; then
        printf '%s already exists, leaving it alone\n' "$dst"
        return 0
    fi
    cp "$src" "$dst" && chmod 600 "$dst" \
        && printf 'created %s (mode 600) - now edit in your SSIDs/passphrases\n' "$dst"
}

# AP_SSID_<n> / AP_PSK_<n> pairs -> KNOWN_PSK[ssid]=psk
build_psk_map() {
    declare -gA KNOWN_PSK=()
    local i=1 ssid_var psk_var ssid
    while :; do
        ssid_var="AP_SSID_$i"; psk_var="AP_PSK_$i"
        ssid=${!ssid_var:-}
        [ -n "$ssid" ] || break
        KNOWN_PSK["$ssid"]=${!psk_var:-}
        i=$((i+1))
    done
}

# --------------------------------------------------------------------- iface
detect_iface() {
    if [ -n "${WIFI_IFACE:-}" ]; then printf '%s' "$WIFI_IFACE"; return 0; fi
    nmcli -t -f DEVICE,TYPE device 2>/dev/null | awk -F: '$2=="wifi"{print $1; exit}'
}

# Current link state straight from the driver (works unprivileged).
# All of these need $IFACE to be set by the calling script.
cur_ssid()    { iw dev "$IFACE" link 2>/dev/null | sed -n 's/^[[:space:]]*SSID: //p' | head -1; }
cur_bssid()   { iw dev "$IFACE" link 2>/dev/null | awk '/^Connected to/{print $3; exit}'; }
# multiline output keeps profile names containing ':' intact
cur_profile() {
    local d='' n=''
    while IFS= read -r line; do
        case "$line" in
            DEVICE:*) d=$(trim "${line#DEVICE:}") ;;
            NAME:*)   n=$(trim "${line#NAME:}")
                      [ "$d" = "$IFACE" ] && { printf '%s' "$n"; return 0; } ;;
        esac
    done < <(nmcli -m multiline -f DEVICE,NAME connection show --active 2>/dev/null)
}
ip4()         { ip -4 -o addr show "$IFACE" 2>/dev/null | awk '{print $4}'; }

# ---------------------------------------------------------------- privileges
# Sets SUDO ('' = already root) and PW when a password had to be collected.
SUDO=''; PW=''
need_root_if_connecting() {
    [ "$EUID" -eq 0 ] && return 0
    [ -n "$PW" ] && { SUDO='sudo'; return 0; }
    [ -t 0 ] || { printf 'error: need a terminal for the sudo prompt (or run via sudo)\n' >&2; return 1; }
    printf 'sudo password for %s: ' "$(id -un)" >&2
    IFS= read -rs PW; echo >&2
    if ! printf '%s\n' "$PW" | sudo -S -p '' -v 2>/dev/null; then
        printf 'error: sudo authentication failed\n' >&2
        PW=''; return 1
    fi
    SUDO='sudo'
}

# Hand the log back to the invoking user so a root-written log stays readable.
fix_log_owner() {
    [ "$EUID" -eq 0 ] || return 0
    mkdir -p "$LOG_DIR"; touch "$1" 2>/dev/null
    chown "${SUDO_UID:-0}:${SUDO_GID:-0}" "$1" "$LOG_DIR" 2>/dev/null
    chmod 664 "$1" 2>/dev/null
}
