#!/usr/bin/env bash
# wifi.sh - list visible Wi-Fi networks and connect to one, simply.
#
#   wifi.sh                     interactive menu
#   wifi.sh --connect [SSID]    non-interactive; default = PREFERRED_SSID
#   wifi.sh --status            print the current link and exit (read-only)
#   wifi.sh --list              print the scan table and exit (read-only)
#   wifi.sh --init              create .env.local from .env.example (0600)
#
# Network names and passphrases come from .env.local (gitignored), never from
# this file. Run plain - it asks for the sudo password once - or under sudo.
# If the target is a different SSID than the one you are on, the switch is
# handed to a detached root worker (setsid/nohup) so an SSH drop cannot kill
# it midway, and it rolls back to the network you came from on failure.

set -uo pipefail

SELF=$(readlink -f "${BASH_SOURCE[0]}")
DIR=$(dirname "$SELF")
# shellcheck source=lib/common.sh
. "$DIR/lib/common.sh"

LOG="$LOG_DIR/wifi.log"

usage() { sed -n '2,/^$/p' "$SELF" | sed 's/^# \{0,1\}//'; }

# ================================================================== scanning
declare -a R_SSID=() R_BSSID=() R_CHAN=() R_BAND=() R_SIG=() R_SEC=() R_USE=()
declare -a D_SSID=() D_BSSID=() D_CHAN=() D_BAND=() D_SIG=() D_SEC=() D_USE=()
declare -A PROF=()

scan() {
    R_SSID=(); R_BSSID=(); R_CHAN=(); R_BAND=(); R_SIG=(); R_SEC=(); R_USE=()
    local iu='' ssid='' bssid='' chan='' freq='' sig='' sec='' v
    while IFS= read -r line; do
        case "$line" in
            IN-USE:*)   iu=$(trim "${line#IN-USE:}") ;;
            SSID:*)     v=${line#SSID:};     ssid=$(trim "$v"); ssid=${ssid//\\:/:} ;;
            BSSID:*)    bssid=$(trim "${line#BSSID:}") ;;
            CHAN:*)     chan=$(trim "${line#CHAN:}") ;;
            FREQ:*)     freq=$(trim "${line#FREQ:}") ;;
            SIGNAL:*)   sig=$(trim "${line#SIGNAL:}") ;;
            SECURITY:*) sec=$(trim "${line#SECURITY:}")
                        R_SSID+=("$ssid"); R_BSSID+=("$bssid"); R_CHAN+=("$chan")
                        R_BAND+=("$(band_of "$freq")"); R_SIG+=("$sig")
                        R_SEC+=("$sec"); R_USE+=("$iu")
                        iu='' ssid='' bssid='' chan='' freq='' sig='' sec='' ;;
        esac
    done < <(nmcli -m multiline -f IN-USE,SSID,BSSID,CHAN,FREQ,SIGNAL,SECURITY \
                  dev wifi list --rescan yes 2>/dev/null)
}

# Parsed via multiline output so profile names containing ':' survive.
load_profiles() {
    PROF=()
    local t='' n=''
    while IFS= read -r line; do
        case "$line" in
            TYPE:*) t=$(trim "${line#TYPE:}") ;;
            NAME:*) n=$(trim "${line#NAME:}")
                    [ "$t" = 'wifi' ] && [ -n "$n" ] && PROF["$n"]=1 ;;
        esac
    done < <(nmcli -m multiline -f TYPE,NAME connection show 2>/dev/null)
}

# One row per SSID+band, strongest BSSID wins.
build_menu() {
    D_SSID=(); D_BSSID=(); D_CHAN=(); D_BAND=(); D_SIG=(); D_SEC=(); D_USE=()
    local -A best=()
    declare -a order=()
    local i key
    for i in "${!R_SSID[@]}"; do
        key="${R_SSID[$i]}@${R_BAND[$i]}"
        if [ -z "${best[$key]:-}" ]; then
            best[$key]=$i; order+=("$key")
        elif [ "${R_SIG[$i]}" -gt "${R_SIG[${best[$key]}]}" ] 2>/dev/null; then
            best[$key]=$i
        fi
    done
    for key in "${order[@]}"; do
        i=${best[$key]}
        D_SSID+=("${R_SSID[$i]}"); D_BSSID+=("${R_BSSID[$i]}"); D_CHAN+=("${R_CHAN[$i]}")
        D_BAND+=("${R_BAND[$i]}"); D_SIG+=("${R_SIG[$i]}"); D_SEC+=("${R_SEC[$i]}")
        D_USE+=("${R_USE[$i]}")
    done
}

print_menu() {
    printf '\n  %-3s %-3s %-30s %-5s %-4s %-7s %-12s %s\n' \
           '#' '' 'SSID' 'BAND' 'CH' 'SIGNAL' 'SECURITY' 'SAVED'
    printf '  %s\n' "$(printf '%.0s-' {1..84})"
    local i ssid mark saved
    for i in "${!D_SSID[@]}"; do
        ssid=${D_SSID[$i]}
        [ -z "$ssid" ] || [ "$ssid" = "--" ] && ssid='(hidden)'
        mark=' '; [ -n "${D_USE[$i]}" ] && mark='*'
        saved='-'; [ -n "${PROF[${D_SSID[$i]}]:-}" ] && saved='yes'
        printf '  %-3s %-3s %-30.30s %-5s %-4s %-7s %-12s %s\n' \
               "$((i+1))" "$mark" "$ssid" "${D_BAND[$i]} GHz" \
               "${D_CHAN[$i]}" "${D_SIG[$i]}%" "${D_SEC[$i]:-open}" "$saved"
    done
    printf '\n  (* = currently in use, %s)\n' "$IFACE"
}

# ==================================================================== worker
# --worker <ssid> <bssid> <psk|-> <profile|-> [fb-profile] [fb-bssid]
# The last two name the link we are on *now*, so a failed switch rolls back.
worker() {
    [ $# -ge 4 ] || { log "ERROR: worker needs <ssid> <bssid> <psk|-> <profile|->"; return 1; }
    local ssid=$1 bssid=$2 psk=$3 profile=$4
    local fbprof=${5:--} fbbssid=${6:--} rc=1
    local -a args

    log "=== connect worker: target='$ssid' ($bssid) profile='$profile' fallback='$fbprof' ($fbbssid) ==="
    if [ "$EUID" -ne 0 ]; then log "ERROR: worker not root"; return 1; fi

    if [ "$profile" != '-' ]; then
        args=(connection up "$profile")
        [ -n "$bssid" ] && args+=(ap "$bssid")
    elif [ "$psk" != '-' ]; then
        args=(dev wifi connect "$ssid")
        [ -n "$bssid" ] && args+=(bssid "$bssid")
        args+=(password "$psk" ifname "$IFACE")
    else
        args=(dev wifi connect "$ssid")
        [ -n "$bssid" ] && args+=(bssid "$bssid")
        args+=(ifname "$IFACE")
    fi
    nmcli --wait "$WAIT" "${args[@]}" >>"$LOG" 2>&1
    rc=$?
    log "nmcli rc=$rc; settling"

    # Verify we really landed on the target - a 0 exit code is not proof.
    local i now_ssid='' now_bssid=''
    for i in 1 2 3 4 5 6 7 8 9 10; do
        sleep 2
        now_bssid=$(cur_bssid); now_ssid=$(cur_ssid)
        [ -n "$now_bssid" ] && break
    done

    if [ "$now_bssid" = "$bssid" ]; then
        log "SUCCESS: joined '$now_ssid' ($now_bssid) ip=$(ip4)"
        log "=== worker done ==="
        return 0
    fi
    if [ "$now_ssid" = "$ssid" ]; then
        log "SUCCESS: joined '$now_ssid' on $now_bssid (requested $bssid), ip=$(ip4)"
        log "=== worker done ==="
        return 0
    fi

    log "FAILED to join '$ssid' (rc=$rc); currently on '${now_ssid:-nothing}' (${now_bssid:-none})"

    if [ "$fbprof" != '-' ] && [ -n "$fbprof" ]; then
        args=(connection up "$fbprof")
        if [ -n "$fbbssid" ] && [ "$fbbssid" != '-' ]; then args+=(ap "$fbbssid"); fi
        log "falling back to previous network: profile '$fbprof' ap '${fbbssid}'"
        nmcli --wait "$WAIT" "${args[@]}" >>"$LOG" 2>&1
        log "fallback rc=$?"
    else
        log "no previous network recorded - nothing to fall back to"
    fi

    log "now on '$(cur_ssid)' ($(cur_bssid)) ip=$(ip4)"
    log "=== worker done ==="
    return 1
}

# ==================================================================== status
# dBm -> 0..100, the usual meter approximation.
signal_pct() {
    local d=${1%% *} p
    [ -n "$d" ] || return 0
    p=$(( 2 * (d + 100) ))
    [ "$p" -lt 0 ]   && p=0
    [ "$p" -gt 100 ] && p=100
    printf '%s' "$p"
}

# Non-Wi-Fi active connections, e.g. VPN tunnels: "name (ip), name (ip)".
other_links() {
    local t='' d='' n='' a='' out=''
    while IFS= read -r line; do
        case "$line" in
            TYPE:*)   t=$(trim "${line#TYPE:}") ;;
            DEVICE:*) d=$(trim "${line#DEVICE:}") ;;
            NAME:*)   n=$(trim "${line#NAME:}")
                      case "$t" in
                          wifi|loopback|'') ;;
                          *) a=$(ip -4 -o addr show dev "$d" 2>/dev/null | awk '{print $4}' | head -1)
                             out+="${out:+, }$n${a:+ ($a)}" ;;
                      esac ;;
        esac
    done < <(nmcli -m multiline -f TYPE,DEVICE,NAME connection show --active 2>/dev/null)
    printf '%s' "$out"
}

print_status() {
    local state ssid bssid prof info link freq sig txr rxr chan width gw dns others
    state=$(nmcli -g GENERAL.STATE device show "$IFACE" 2>/dev/null)
    ssid=$(cur_ssid); bssid=$(cur_bssid); prof=$(cur_profile)
    info=$(iw dev "$IFACE" info 2>/dev/null)
    link=$(iw dev "$IFACE" link 2>/dev/null)
    chan=$(printf '%s\n'  "$info" | sed -n 's/.*channel \([0-9]*\).*/\1/p' | head -1)
    width=$(printf '%s\n' "$info" | sed -n 's/.*width: *\([0-9]*\) MHz.*/\1/p' | head -1)
    freq=$(printf '%s\n'  "$link" | sed -n 's/^[[:space:]]*freq: *//p' | head -1)
    sig=$(printf '%s\n'   "$link" | sed -n 's/^[[:space:]]*signal: *\(-*[0-9]*\) dBm.*/\1/p' | head -1)
    txr=$(printf '%s\n'   "$link" | awk '/^[[:space:]]*tx bitrate:/{print $3, $4; exit}')
    rxr=$(printf '%s\n'   "$link" | awk '/^[[:space:]]*rx bitrate:/{print $3, $4; exit}')
    gw=$(ip route show default 2>/dev/null \
         | awk -v d="$IFACE" '$0 ~ ("dev " d "( |$)"){for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')
    dns=$(nmcli -g IP4.DNS device show "$IFACE" 2>/dev/null | paste -sd' ' -)
    dns=$(trim "$dns")
    others=$(other_links)

    printf 'Interface  : %s\n' "$IFACE"
    printf 'State      : %s\n' "${state:-unknown}"

    if [ -z "$bssid" ]; then
        printf 'Link       : not connected\n'
        [ -n "$others" ] && printf 'Also active: %s\n' "$others"
        return 1
    fi

    printf 'SSID       : %s\n' "$ssid"
    printf 'BSSID      : %s\n' "$bssid"
    printf 'Profile    : %s\n' "${prof:-<none>}"
    if [ -n "$freq" ]; then
        printf 'Link       : %s GHz ch%s (%s MHz%s)\n' \
            "$(band_of "${freq%%.*}")" "${chan:-?}" "${freq%%.*}" \
            "${width:+, ${width} MHz wide}"
    fi
    if [ -n "$sig" ]; then
        printf 'Signal     : %s dBm (%s%%)\n' "$sig" "$(signal_pct "$sig")"
    fi
    [ -n "$txr" ] && printf 'TX rate    : %s\n' "$txr"
    [ -n "$rxr" ] && printf 'RX rate    : %s\n' "$rxr"
    printf 'IPv4       : %s\n' "$(ip4)"
    printf 'Gateway    : %s\n' "${gw:-<none>}"
    printf 'DNS        : %s\n' "${dns:-<none>}"
    [ -n "$others" ] && printf 'Also active: %s\n' "$others"
    return 0
}

# ============================================================ worker re-entry
# Keep this first: it must run before option parsing, and it needs $IFACE.
if [ "${1:-}" = "--worker" ]; then
    load_env >/dev/null 2>&1 || true
    IFACE=$(detect_iface)
    [ -n "$IFACE" ] || { log "ERROR: no Wi-Fi interface"; exit 1; }
    shift; worker "$@"; exit $?
fi

# ================================================================ arguments
# Handled before the env file is read, so --help/--init work on a fresh
# clone (and on machines without Wi-Fi) without spurious warnings.
MODE='menu'; CONNECT_SSID=''
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)   usage; exit 0 ;;
        --init)      env_init; exit $? ;;
        -l|--list)   MODE='list' ;;
        -s|--status) MODE='status' ;;
        -c|--connect) MODE='connect'
                      if [ $# -ge 2 ] && [ "${2#-}" = "$2" ]; then
                          CONNECT_SSID=$2; shift
                      fi ;;
        --connect=*) MODE='connect'; CONNECT_SSID=${1#*=} ;;
        *)           printf 'error: unknown argument %s (try --help)\n' "$1" >&2; exit 2 ;;
    esac
    shift
done

# =========================================================== env + interface
# --status needs the interface only; skip the env warning and the scan.
if [ "$MODE" = 'status' ]; then
    load_env >/dev/null 2>&1 || true
    IFACE=$(detect_iface)
    [ -n "$IFACE" ] || die "no Wi-Fi interface found (set WIFI_IFACE in .env.local)"
    print_status
    exit $?
fi

load_env || printf 'warning: no .env.local found - known passphrases unavailable (run %s --init)\n' "$SELF" >&2
build_psk_map
IFACE=$(detect_iface)
[ -n "$IFACE" ] || die "no Wi-Fi interface found (set WIFI_IFACE in .env.local)"

# ===================================================================== main
fix_log_owner "$LOG"
load_profiles
scan
build_menu

if [ "$MODE" = 'list' ]; then
    print_menu
    exit 0
fi

[ "${#D_SSID[@]}" -gt 0 ] || die "no networks found on $IFACE"

# What we are on right now - used for the SSH-drop warning and for rollback.
CUR=$(cur_ssid)
FB_PROF=$(cur_profile)
FB_BSSID=$(cur_bssid)
[ -n "$FB_PROF" ]  || FB_PROF='-'
[ -n "$FB_BSSID" ] || FB_BSSID='-'

if [ "$MODE" = 'connect' ]; then
    # Pick the strongest visible row for the wanted SSID.
    SSID=${CONNECT_SSID:-${PREFERRED_SSID:-}}
    [ -n "$SSID" ] || die "no SSID given and PREFERRED_SSID is unset in ${ENV_USED:-the env file}"

    if [ "$SSID" = "$CUR" ]; then
        echo "Already connected to '$SSID' ($(cur_bssid)) ip=$(ip4)"
        exit 0
    fi

    SEL=''
    for i in "${!D_SSID[@]}"; do
        [ "${D_SSID[$i]}" = "$SSID" ] || continue
        if [ -z "$SEL" ] || [ "${D_SIG[$i]}" -gt "${D_SIG[$SEL]}" ] 2>/dev/null; then
            SEL=$i
        fi
    done
    [ -n "$SEL" ] || die "'$SSID' is not in range on $IFACE"
else
    # Interactive selection.
    while :; do
        print_menu
        printf '\n  Choose a number to connect, [r]escan, [q]uit: '
        IFS= read -r choice || exit 0
        case "$choice" in
            q|Q|'') exit 0 ;;
            r|R)    scan; build_menu; continue ;;
        esac
        case "$choice" in
            ''|*[!0-9]*) echo "  not a number"; continue ;;
        esac
        if [ "$choice" -lt 1 ] || [ "$choice" -gt "${#D_SSID[@]}" ]; then
            echo "  out of range"; continue
        fi
        break
    done
    SEL=$((choice-1))
    SSID=${D_SSID[$SEL]}
    if [ -z "$SSID" ] || [ "$SSID" = '--' ]; then
        printf '  Network is hidden - type its SSID: '
        IFS= read -r SSID
        [ -n "$SSID" ] || { echo "  aborted"; exit 1; }
    fi
fi

BSSID=${D_BSSID[$SEL]:-}
SEC=${D_SEC[$SEL]:-}
BAND=${D_BAND[$SEL]:-}
CHAN=${D_CHAN[$SEL]:-}
SIG=${D_SIG[$SEL]:-}
PROFILE='-'; [ -n "${PROF[$SSID]:-}" ] && PROFILE=$SSID

# Pointless to fall back onto the very network we are trying to join.
[ "$FB_PROF" = "$SSID" ] && FB_PROF='-'
[ "$FB_PROF" = "$PROFILE" ] && FB_PROF='-'
[ "$FB_BSSID" = "$BSSID" ] && FB_BSSID='-'

# 802.1X/EAP needs per-user credentials; a bare passphrase cannot do it.
case "$SEC" in
    *802.1[Xx]*)
        [ "$PROFILE" != '-' ] || die "'$SSID' is an 802.1X network and has no saved profile - connect once with nmtui/nmcli to store the credentials" ;;
esac

# Passphrase: a saved profile needs none; otherwise .env.local, then a prompt.
PSK='-'
if [ "$PROFILE" = '-' ] && [ -n "$SEC" ] && [ "$SEC" != '--' ]; then
    if [ -n "${KNOWN_PSK[$SSID]:-}" ]; then
        PSK=${KNOWN_PSK[$SSID]}
        echo "using passphrase from ${ENV_USED##*/} for '$SSID'"
    elif [ "$SSID" = "${PREFERRED_SSID:-}" ] && [ -n "${PREFERRED_PSK:-}" ]; then
        PSK=$PREFERRED_PSK
        echo "using PREFERRED_PSK for '$SSID'"
    elif [ -t 0 ]; then
        printf "Password for '%s': " "$SSID"
        IFS= read -rs PSK; echo
        [ -n "$PSK" ] || { echo "aborted"; exit 1; }
    else
        die "no passphrase known for '$SSID' - add AP_SSID_<n>/AP_PSK_<n> to ${ENV_USED##*/}"
    fi
fi

need_root_if_connecting || exit 1

# ================================================================== handoff
if [ "$SSID" = "$CUR" ]; then
    # Same SSID (e.g. band re-select): no reason to detach, show it inline.
    echo "Re-selecting '$SSID' ($BSSID, ${BAND} GHz ch${CHAN}) - no SSH drop expected."
    if [ -n "$SUDO" ]; then
        printf '%s\n' "$PW" | $SUDO -S -p '' "$SELF" --worker \
            "$SSID" "$BSSID" "$PSK" "$PROFILE" "$FB_PROF" "$FB_BSSID"
    else
        "$SELF" --worker "$SSID" "$BSSID" "$PSK" "$PROFILE" "$FB_PROF" "$FB_BSSID"
    fi
    rc=$?
    echo "log: $LOG"
    tail -n 3 "$LOG" 2>/dev/null
    [ "$rc" -eq 0 ] || printf 'error: could not associate with %s (see %s)\n' "$SSID" "$LOG" >&2
    exit "$rc"
fi

cat <<EOF
Switching '$CUR' -> '$SSID' ($BSSID, ${BAND} GHz ch${CHAN}, ${SIG}%)
Your SSH session will drop. The switch runs detached, so it will finish
without you, and rolls back to '$CUR' if it fails. Progress goes to:
    $LOG
EOF
log "=== launch by ${SUDO_USER:-$(id -un)}: '$CUR' -> '$SSID' ($BSSID) ==="

if [ "$EUID" -eq 0 ]; then
    setsid nohup "$SELF" --worker \
        "$SSID" "$BSSID" "$PSK" "$PROFILE" "$FB_PROF" "$FB_BSSID" \
        </dev/null >>"$LOG" 2>&1 &
else
    printf '%s\n' "$PW" \
        | setsid nohup sudo -S -p '' "$SELF" --worker \
          "$SSID" "$BSSID" "$PSK" "$PROFILE" "$FB_PROF" "$FB_BSSID" \
          </dev/null >>"$LOG" 2>&1 &
fi
disown 2>/dev/null || true
sleep 1
echo
echo "Detached. Reconnect and check:  tail -f $LOG"
